#!/usr/bin/env node
// Spawns `freesky mcp` and speaks the Model Context Protocol to it over stdio.
//
//   node scripts/verify-mcp.mjs [--as-app] <freesky executable or FreeSky.app> <running app id>
//
// Exits 0 when every exchange is answered as the protocol requires.
//
// --as-app opens the installed FreeSky.app through LaunchServices instead of starting the
// executable: macOS judges a launched program by its own privacy grants, while a child
// process inherits the grants of whatever started it.
import { execFileSync, spawn } from "node:child_process";
import { constants as fsConstants, closeSync, createWriteStream, existsSync, mkdtempSync, openSync, readFileSync, readSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { PassThrough } from "node:stream";

// The shell check passes the mode through the environment: an empty word list cannot carry a flag.
const asApp = process.argv.includes("--as-app") || process.env.FREESKY_AS_APP === "1";
const [freesky, app] = process.argv.slice(2).filter((argument) => !argument.startsWith("--"));
if (!freesky || !app) {
  console.error("usage: verify-mcp.mjs [--as-app] <freesky executable or FreeSky.app> <running app id>");
  process.exit(2);
}

let serverProcess;
let serverStdin;
let serverStdout;
let exited;
// The folder of the named pipes, removed whatever ends this run: without that each run left one.
let pipes = "";
let stderrFile = "";
process.on("exit", (code) => {
  if (code !== 0 && stderrFile && existsSync(stderrFile)) {
    const errText = readFileSync(stderrFile, "utf8").trim();
    if (errText) console.error(errText);
  }
  if (pipes) rmSync(pipes, { recursive: true, force: true });
});
if (asApp) {
  const directory = mkdtempSync(join(tmpdir(), "freesky-mcp-"));
  pipes = directory;
  const [input, output, errors] = ["in", "out", "err"].map((name) => join(directory, name));
  stderrFile = errors;
  execFileSync("mkfifo", [input, output]);
  // This side takes both ends before the app is launched. A server whose input has no writer yet
  // finds the pipe at its end and exits at once, and LaunchServices does not wait for anyone. The
  // write end of a pipe can be taken only while a reader holds it, so this side is that reader for
  // a moment; the app's own end is the reader from then on.
  const outputEnd = openSync(output, fsConstants.O_RDONLY | fsConstants.O_NONBLOCK);
  const standInReader = openSync(input, fsConstants.O_RDONLY | fsConstants.O_NONBLOCK);
  const inputEnd = openSync(input, fsConstants.O_WRONLY | fsConstants.O_NONBLOCK);
  closeSync(standInReader);
  const environment = ["FREESKY_HOME", "FREESKY_CONFIG"]
    .filter((name) => process.env[name])
    .flatMap((name) => ["--env", `${name}=${process.env[name]}`]);
  serverProcess = spawn(
    "open", ["-n", "-g", "-W", ...environment, "--stdin", input, "--stdout", output, "--stderr", errors, freesky, "--args", "mcp"],
    { stdio: ["ignore", "ignore", "inherit"] }
  );
  exited = new Promise((resolve) => serverProcess.on("exit", (code) => resolve(code ?? 1)));
  serverStdin = createWriteStream(input, { fd: inputEnd });
  serverStdout = readPipeInSteps(outputEnd);
  // Nothing is written before the app holds the other end of the input: a write to a pipe that
  // nobody reads fails with EPIPE. The write end can be opened again only while some reader holds
  // the pipe, and this side is no longer one.
  const inputDeadline = Date.now() + 30_000;
  for (;;) {
    try {
      closeSync(openSync(input, fsConstants.O_WRONLY | fsConstants.O_NONBLOCK));
      break;
    } catch (error) {
      if (error.code !== "ENXIO") throw error;
    }
    if (Date.now() > inputDeadline) {
      console.error("FAIL  MCP: the server launched through LaunchServices never opened its pipes");
      serverProcess.kill();
      process.exit(1);
    }
    await new Promise((resolve) => setTimeout(resolve, 20));
  }
} else {
  const child = spawn(freesky, ["mcp"], { stdio: ["pipe", "pipe", "inherit"] });
  serverProcess = child;
  serverStdin = child.stdin;
  serverStdout = child.stdout;
  exited = new Promise((resolve) => child.on("exit", resolve));
}

const pending = new Map();
const nullWaiters = [];
const unexpectedMessages = [];
let invalidJsonLines = 0;
let nextId = 1;
let buffer = "";

/** What the read end of a pipe has to give, as a stream. The end was opened without blocking, and
 * on macOS a read stream over such an end fails with EAGAIN or ends at once, so the pipe is read
 * in small steps instead. While no writer holds the pipe it reads as at its end, so that is waited
 * for; it is the end only once a writer has been there. */
function readPipeInSteps(fd) {
  const stream = new PassThrough();
  const chunk = Buffer.alloc(65536);
  const deadline = Date.now() + 30_000;
  let connected = false;
  (async () => {
    for (;;) {
      let count = 0;
      let nothingToRead = false;
      try {
        count = readSync(fd, chunk, 0, chunk.length, null);
      } catch (error) {
        if (error.code === "EAGAIN") nothingToRead = true;
        else if (error.code !== "EOF") return stream.destroy(error);
      }
      if (count > 0) {
        connected = true;
        stream.write(chunk.subarray(0, count));
      } else if (nothingToRead) {
        connected = true;
      } else if (connected) {
        closeSync(fd);
        return stream.end();
      } else if (Date.now() > deadline) {
        return stream.destroy(new Error("the server launched through LaunchServices never opened its pipes"));
      }
      await new Promise((resolve) => setTimeout(resolve, 10));
    }
  })();
  return stream;
}

serverStdout.setEncoding("utf8");
// A server that goes away must fail the run, not leave it waiting for an answer.
serverStdout.on("end", () => {
  if (pending.size > 0) {
    console.error(`FAIL  MCP: the server closed its output with ${pending.size} request(s) unanswered`);
    process.exit(1);
  }
});
serverStdout.on("error", (error) => {
  console.error(`FAIL  MCP: ${error.message}`);
  process.exit(1);
});
serverStdin.on("error", (error) => {
  console.error(`FAIL  MCP: the server's input could not be written: ${error.message}`);
  process.exit(1);
});
serverStdout.on("data", (chunk) => {
  buffer += chunk;
  let end;
  while ((end = buffer.indexOf("\n")) >= 0) {
    const line = buffer.slice(0, end);
    buffer = buffer.slice(end + 1);
    if (!line.trim()) continue;
    let message;
    try {
      message = JSON.parse(line);
    } catch {
      invalidJsonLines += 1;
      console.error(`FAIL  MCP: server emitted invalid JSON on stdout: ${line.slice(0, 200)}`);
      continue;
    }
    const waiter = pending.get(message.id);
    if (waiter) {
      pending.delete(message.id);
      waiter(message);
    } else if (message.id === null && nullWaiters.length > 0) {
      nullWaiters.shift()(message);
    } else {
      unexpectedMessages.push(message);
    }
  }
});

function request(method, params = {}, customId = undefined) {
  const id = customId !== undefined ? customId : nextId++;
  return new Promise((resolve) => {
    pending.set(id, resolve);
    serverStdin.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
  });
}

function sendRawExpectNullId(line) {
  return new Promise((resolve) => {
    nullWaiters.push(resolve);
    serverStdin.write(line + "\n");
  });
}

function sendRawWithId(payload, id) {
  return new Promise((resolve) => {
    pending.set(id, resolve);
    serverStdin.write(JSON.stringify(payload) + "\n");
  });
}

let failed = 0;
function check(name, condition) {
  if (condition) console.log(`ok    MCP: ${name}`);
  else {
    failed += 1;
    console.log(`FAIL  MCP: ${name}`);
  }
}
const errorCode = (message) => message?.error?.code;
const parseJson = (text) => {
  if (typeof text !== "string") return null;
  try { return JSON.parse(text); } catch { return null; }
};
const toolError = (message) => {
  const block = message?.result?.content?.[0];
  return message?.result?.isError && block?.type === "text" ? parseJson(block.text) : null;
};

const timeout = setTimeout(() => {
  console.error("FAIL  MCP: no answer within 60 seconds");
  serverProcess.kill();
  process.exit(1);
}, 60_000);

const initialized = await request("initialize", { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "verify-mcp", version: "0" } });
check("initialize answers with a protocol version and server info", typeof initialized?.result?.protocolVersion === "string" && initialized?.result?.serverInfo?.name === "freesky");
serverStdin.write(JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }) + "\n");
serverStdin.write(JSON.stringify({ jsonrpc: "2.0", method: "notifications/cancelled", params: { requestId: 999 } }) + "\n");
serverStdin.write(JSON.stringify({ jsonrpc: "2.0", method: "ping" }) + "\n");

const ping = await request("ping");
check("ping answers with an empty result and notifications got no reply", ping?.id === 2 && ping?.result && Object.keys(ping.result).length === 0 && unexpectedMessages.length === 0);

const stringPing = await request("ping", {}, "str-id-42");
check("string request IDs are echoed verbatim", stringPing?.id === "str-id-42" && stringPing?.result && Object.keys(stringPing.result).length === 0);

const parseErr = await sendRawExpectNullId("{not valid json");
check("malformed JSON returns JSON-RPC parse error -32700", errorCode(parseErr) === -32700 && parseErr?.id === null);

const invalidReq = await sendRawWithId({ jsonrpc: "1.0", id: "bad-ver", method: "ping" }, "bad-ver");
check("invalid JSON-RPC request returns -32600", errorCode(invalidReq) === -32600 && invalidReq?.id === "bad-ver");

const unknownMethod = await request("no/such_method");
check("unknown method returns JSON-RPC -32601", errorCode(unknownMethod) === -32601);

const listed = await request("tools/list");
const tools = listed?.result?.tools ?? [];
const names = tools.map((tool) => tool.name);
check(
  "tools/list names every tool once",
  JSON.stringify(names) === JSON.stringify(["list_apps", "get_app_state", "click", "drag", "scroll", "type_text", "press_key", "paste", "set_value", "select_text", "perform_secondary_action"])
);
check("every tool schema is an object with properties", tools.every((tool) => tool.inputSchema?.type === "object" && typeof tool.inputSchema.properties === "object"));
const toolByName = Object.fromEntries(tools.map((t) => [t.name, t.inputSchema?.properties ?? {}]));
check(
  "schemas accept scroll float pages, paste md, click key & duration, press_key duration, get_app_state diff/settle, set_value submit",
  toolByName.scroll?.pages?.type === "number" &&
    Array.isArray(toolByName.paste?.format?.enum) &&
    toolByName.paste.format.enum.includes("md") &&
    Boolean(toolByName.click?.key) &&
    toolByName.click?.duration?.type === "number" &&
    toolByName.press_key?.duration?.type === "number" &&
    Boolean(toolByName.get_app_state?.disable_diff) &&
    Boolean(toolByName.get_app_state?.wait_for_settle) &&
    Boolean(toolByName.set_value?.submit)
);

const listedApps = await request("tools/call", { name: "list_apps", arguments: {} });
const appsPayload = parseJson(listedApps?.result?.content?.[0]?.text);
const listedEntries = Array.isArray(appsPayload?.apps) ? appsPayload.apps : [];
const firstNotRunning = listedEntries.findIndex((a) => a.is_running === false);
const runningAfterNotRunning = firstNotRunning >= 0 && listedEntries.slice(firstNotRunning).some((a) => a.is_running === true);
check("list_apps returns an apps array containing the running app", !toolError(listedApps) && listedEntries.some((a) => a.id === app));
check(
  "list_apps returns display_name, includes installed apps by default, and orders running apps first",
  listedEntries.length > 0 &&
    listedEntries.every((a) => typeof a.display_name === "string" && a.display_name.length > 0) &&
    firstNotRunning >= 0 &&
    !runningAfterNotRunning
);

const unknown = await request("tools/call", { name: "no_such_tool" });
check("an unknown tool is a JSON-RPC invalid-params error", errorCode(unknown) === -32602);

const badArgsContainer = await request("tools/call", { name: "list_apps", arguments: "not-an-object" });
check("non-object tools/call arguments are rejected", errorCode(badArgsContainer) === -32600 || errorCode(badArgsContainer) === -32602 || toolError(badArgsContainer)?.code === "invalidArgument");

const missing = await request("tools/call", { name: "click", arguments: {} });
check("a missing app is reported to the model as an error result", toolError(missing)?.code === "invalidArgument");

const badType = await request("tools/call", { name: "click", arguments: { app, element_index: true } });
check("boolean passed as integer argument is rejected as invalidArgument", toolError(badType)?.code === "invalidArgument");

const observed = await request("tools/call", { name: "get_app_state", arguments: { app, screenshot: true, disable_diff: true } });
const stateError = toolError(observed);
if (stateError) {
  check("get_app_state reports why it could not observe", stateError.code === "permissionsNotGranted");
  console.log(`      ${stateError.code}: ${stateError.message}`);
} else {
  const blocks = observed?.result?.content ?? [];
  const header = blocks[0]?.type === "text" ? parseJson(blocks[0].text) : null;
  check("get_app_state returns a header, then the accessibility text", header?.app === app && header?.diff === false && typeof blocks[1]?.text === "string" && blocks[1].text.includes("Increment"));
  if (header?.screenshot) {
    const imgBlock = blocks.find((b) => b.type === "image");
    const pngMagic = imgBlock?.data ? Buffer.from(imgBlock.data, "base64").subarray(0, 4).toString("hex") : "";
    check("get_app_state attaches a valid PNG image block", imgBlock?.mimeType === "image/png" && pngMagic === "89504e47");
  } else {
    console.log("note  MCP: Screen Recording unavailable; skipping PNG image block assertion");
  }
  const secondState = await request("tools/call", { name: "get_app_state", arguments: { app, screenshot: false } });
  const secondBlocks = secondState?.result?.content ?? [];
  const secondHeader = secondBlocks[0]?.type === "text" ? parseJson(secondBlocks[0].text) : null;
  check("get_app_state 2nd call on same window returns diff: true", !toolError(secondState) && secondHeader?.diff === true);
  const fullAgain = await request("tools/call", { name: "get_app_state", arguments: { app, screenshot: false, disable_diff: true } });
  const fullBlocks = fullAgain?.result?.content ?? [];
  const fullHeader = fullBlocks[0]?.type === "text" ? parseJson(fullBlocks[0].text) : null;
  check("get_app_state with disable_diff: true returns diff: false and full tree", !toolError(fullAgain) && fullHeader?.diff === false && (fullBlocks[1]?.text ?? "").includes("Increment"));
  const tree = blocks[1]?.text ?? "";
  const button = Number(tree.match(/^\s*(\d+) button Increment/m)?.[1]);
  check("the Increment button has an element_index", Number.isInteger(button));
  const clicked = await request("tools/call", { name: "click", arguments: { app, element_index: button, return_state: true } });
  const clickError = toolError(clicked);
  const clickBlocks = clicked?.result?.content ?? [];
  const clickHeader = clickBlocks[0]?.type === "text" ? parseJson(clickBlocks[0].text) : null;
  check("click reports how it was delivered", !clickError && clickHeader?.ok === true && typeof clickHeader.method === "string");
  const after = clickBlocks.map((block) => block.text ?? "").join("\n");
  const stateHeader = clickBlocks.slice(1).map((b) => parseJson(b.text)).find((o) => o && o.app === app);
  check("return_state adds the state after the action and preserves window", after.includes("count ") && (!header?.window?.id || stateHeader?.window?.id === header.window.id));
}

check("server emitted only valid JSON lines and no unsolicited replies", invalidJsonLines === 0 && unexpectedMessages.length === 0);

serverStdin.end();
const code = await exited;
clearTimeout(timeout);
if (code !== 0) {
  failed += 1;
  console.log(`FAIL  MCP: the server exited with ${code} after stdin closed`);
}
process.exit(failed === 0 ? 0 : 1);
