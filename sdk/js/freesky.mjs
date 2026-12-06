import { spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import readline from "node:readline";

const DEFAULT_TIMEOUT_MS = 60_000;
const SHUTDOWN_WAIT_MS = 1_500;

export class FreeSkyError extends Error {
  constructor(code, message, details = null) {
    super(message || code);
    this.name = "FreeSkyError";
    this.code = code || "internalError";
    if (details && Object.keys(details).length > 0) {
      this.details = details;
    }
  }
}

export function resolveBinary(customPath) {
  const candidates = [
    customPath,
    process.env.FREESKY_BIN,
    "/Applications/FreeSky.app/Contents/MacOS/freesky",
    path.join(os.homedir(), "Applications", "FreeSky.app", "Contents", "MacOS", "freesky"),
  ].filter(Boolean);

  for (const candidate of candidates) {
    try {
      fs.accessSync(candidate, fs.constants.X_OK);
      return candidate;
    } catch {
      // Try next candidate.
    }
  }
  return "freesky";
}

function tryParseJson(text) {
  if (typeof text !== "string") return null;
  const trimmed = text.trim();
  if (!trimmed.startsWith("{") && !trimmed.startsWith("[")) return null;
  try {
    return JSON.parse(trimmed);
  } catch {
    return null;
  }
}

function makeScreenshot(meta, imageBlock) {
  const info = meta?.screenshot && typeof meta.screenshot === "object" ? meta.screenshot : null;
  const mimeType = imageBlock?.mimeType || "image/png";
  const data = typeof imageBlock?.data === "string" ? imageBlock.data : null;
  if (!info && !data) return null;
  const url = data ? `data:${mimeType};base64,${data}` : info?.path ? `file://${info.path}` : null;
  return {
    ...(info || {}),
    ...(mimeType ? { mimeType } : {}),
    ...(data ? { data } : {}),
    ...(url ? { url } : {}),
  };
}

function parseStateBlocks(blocks) {
  if (!Array.isArray(blocks) || blocks.length === 0) return null;
  let meta = null;
  let text = "";
  let imageBlock = null;
  const extraTexts = [];

  for (const block of blocks) {
    if (!block || typeof block !== "object") continue;
    if (block.type === "image" && typeof block.data === "string") {
      imageBlock = block;
      continue;
    }
    if (block.type === "text" && typeof block.text === "string") {
      if (!meta) {
        const parsed = tryParseJson(block.text);
        if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
          meta = parsed;
          continue;
        }
      }
      extraTexts.push(block.text);
    }
  }

  if (extraTexts.length > 0) {
    text = extraTexts.join("\n");
  }

  if (!meta) {
    return { text, screenshot: makeScreenshot(null, imageBlock), raw: blocks };
  }
  if (meta.return_state_error && typeof meta.return_state_error === "object") {
    return { returnStateError: meta.return_state_error, raw: blocks };
  }

  return {
    app: meta.app ?? null,
    appName: meta.app_name ?? null,
    pid: meta.pid ?? null,
    window: meta.window ?? null,
    windows: Array.isArray(meta.windows) ? meta.windows : [],
    launched: Boolean(meta.launched),
    diff: Boolean(meta.diff),
    elementCount: meta.element_count ?? 0,
    truncated: Boolean(meta.truncated),
    omittedElements: meta.omitted_elements ?? 0,
    elapsedMs: meta.elapsed_ms ?? null,
    warnings: Array.isArray(meta.warnings) ? meta.warnings : [],
    text,
    screenshot: makeScreenshot(meta, imageBlock),
    raw: meta,
  };
}

function parseErrorFromBlocks(blocks, fallbackMessage) {
  if (Array.isArray(blocks)) {
    for (const block of blocks) {
      if (block?.type === "text" && typeof block.text === "string") {
        const parsed = tryParseJson(block.text);
        if (parsed && typeof parsed === "object" && typeof parsed.code === "string") {
          const { code, message, ...details } = parsed;
          return new FreeSkyError(code, message || fallbackMessage, details);
        }
        return new FreeSkyError("internalError", block.text);
      }
    }
  }
  return new FreeSkyError("internalError", fallbackMessage || "FreeSky MCP tool error");
}

function stripUndefined(object) {
  const clean = {};
  for (const [key, value] of Object.entries(object || {})) {
    if (value !== undefined) clean[key] = value;
  }
  return clean;
}

export function createFreeSky(options = {}) {
  const binary = resolveBinary(options.binary);
  const env = options.env ? { ...process.env, ...options.env } : process.env;
  const defaultTimeoutMs = Number.isFinite(options.timeoutMs) && options.timeoutMs > 0
    ? options.timeoutMs
    : DEFAULT_TIMEOUT_MS;

  let child = null;
  let rl = null;
  let initPromise = null;
  let nextId = 1;
  let stderrTail = "";
  const pending = new Map();

  function failAllPending(error) {
    for (const entry of pending.values()) {
      clearTimeout(entry.timer);
      entry.reject(error);
    }
    pending.clear();
  }

  function sendRaw(payload) {
    if (!child || !child.stdin || child.stdin.destroyed) {
      throw new FreeSkyError("workerUnavailable", "FreeSky MCP process is not running.");
    }
    child.stdin.write(`${JSON.stringify(payload)}\n`);
  }

  function request(method, params, timeoutMs = defaultTimeoutMs) {
    const id = nextId++;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        pending.delete(id);
        reject(new FreeSkyError("internalError", `Timed out waiting for FreeSky MCP '${method}' after ${timeoutMs}ms.`));
      }, timeoutMs);
      timer.unref?.();
      pending.set(id, { resolve, reject, timer });
      try {
        sendRaw({ jsonrpc: "2.0", id, method, params });
      } catch (err) {
        clearTimeout(timer);
        pending.delete(id);
        reject(err);
      }
    });
  }

  async function ensureStarted() {
    if (initPromise) return initPromise;
    initPromise = (async () => {
      stderrTail = "";
      const args = Array.isArray(options.args) ? options.args : ["mcp"];
      child = spawn(binary, args, { stdio: ["pipe", "pipe", "pipe"], env });

      child.stderr.on("data", (chunk) => {
        stderrTail = (stderrTail + chunk.toString("utf8")).slice(-4096);
      });

      child.on("error", (err) => {
        const error = new FreeSkyError("workerUnavailable", `Failed to start '${binary}': ${err.message}`);
        initPromise = null;
        child = null;
        failAllPending(error);
      });

      child.on("exit", (code, signal) => {
        const reason = stderrTail.trim() || `exit=${code ?? "null"} signal=${signal ?? "null"}`;
        const error = new FreeSkyError("workerUnavailable", `FreeSky MCP exited unexpectedly (${reason}).`);
        rl?.close();
        rl = null;
        child = null;
        initPromise = null;
        failAllPending(error);
      });

      rl = readline.createInterface({ input: child.stdout, crlfDelay: Infinity });
      rl.on("line", (line) => {
        if (!line.trim()) return;
        let msg;
        try {
          msg = JSON.parse(line);
        } catch {
          return;
        }
        if (msg.id === undefined || msg.id === null) return;
        const entry = pending.get(msg.id);
        if (!entry) return;
        pending.delete(msg.id);
        clearTimeout(entry.timer);
        if (msg.error) {
          const code = msg.error.code === -32602 ? "invalidArgument" : "internalError";
          entry.reject(new FreeSkyError(code, msg.error.message || "JSON-RPC error", { jsonRpcCode: msg.error.code }));
        } else {
          entry.resolve(msg.result);
        }
      });

      await request("initialize", {
        protocolVersion: "2024-11-05",
        capabilities: {},
        clientInfo: { name: "freesky-sdk", version: "0.1.0" },
      });
      sendRaw({ jsonrpc: "2.0", method: "notifications/initialized" });
    })().catch((err) => {
      initPromise = null;
      throw err;
    });
    return initPromise;
  }

  async function callTool(name, args = {}, timeoutMs = defaultTimeoutMs) {
    await ensureStarted();
    const result = await request("tools/call", { name, arguments: stripUndefined(args) }, timeoutMs);
    const blocks = Array.isArray(result?.content) ? result.content : [];
    if (result?.isError) {
      throw parseErrorFromBlocks(blocks, `Tool '${name}' failed.`);
    }
    return blocks;
  }

  async function callAction(name, args = {}) {
    const blocks = await callTool(name, args);
    const first = blocks[0]?.type === "text" ? tryParseJson(blocks[0].text) : null;
    const action = first && typeof first === "object" ? { ...first } : { ok: true };
    if (blocks.length > 1) {
      const parsedState = parseStateBlocks(blocks.slice(1));
      if (parsedState?.returnStateError) {
        action.return_state_error = parsedState.returnStateError;
      } else if (parsedState) {
        action.state = parsedState;
      }
    }
    return action;
  }

  async function close() {
    const proc = child;
    initPromise = null;
    if (!proc) return;
    failAllPending(new FreeSkyError("workerUnavailable", "FreeSky SDK client closed."));
    try {
      proc.stdin?.end();
    } catch {
      // Ignore already closed stdin.
    }
    await new Promise((resolve) => {
      let settled = false;
      const done = () => {
        if (settled) return;
        settled = true;
        resolve();
      };
      proc.once("exit", done);
      const timer = setTimeout(() => {
        try {
          proc.kill("SIGTERM");
        } catch {
          // Process already exited.
        }
        setTimeout(done, 250).unref?.();
      }, SHUTDOWN_WAIT_MS);
      timer.unref?.();
    });
  }

  return {
    target: "mac",
    binary,
    callTool,
    close,

    async list_apps(args = {}) {
      const blocks = await callTool("list_apps", args);
      const payload = blocks[0]?.type === "text" ? tryParseJson(blocks[0].text) : null;
      const apps = Array.isArray(payload?.apps) ? payload.apps : [];
      return apps.map((item) => ({
        ...item,
        id: item.id ?? item.bundle_identifier,
        displayName: item.displayName ?? item.display_name ?? item.name ?? item.id,
        isRunning: item.isRunning ?? Boolean(item.is_running),
      }));
    },

    async get_app_state(args = {}) {
      const normalized = { ...args };
      if (normalized.disable_diff === undefined && normalized.disableDiff !== undefined) {
        normalized.disable_diff = normalized.disableDiff;
      }
      delete normalized.disableDiff;
      const blocks = await callTool("get_app_state", normalized);
      return parseStateBlocks(blocks);
    },

    click(args) {
      return callAction("click", args);
    },
    drag(args) {
      return callAction("drag", args);
    },
    scroll(args) {
      return callAction("scroll", args);
    },
    type_text(args) {
      return callAction("type_text", args);
    },
    press_key(args) {
      return callAction("press_key", args);
    },
    paste(args) {
      return callAction("paste", args);
    },
    set_value(args) {
      return callAction("set_value", args);
    },
    select_text(args) {
      return callAction("select_text", args);
    },
    perform_secondary_action(args) {
      return callAction("perform_secondary_action", args);
    },
  };
}

export const sky = createFreeSky();
export default sky;
