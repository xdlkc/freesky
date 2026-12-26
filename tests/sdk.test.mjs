import assert from "node:assert/strict";
import { test } from "node:test";
import { createFreeSky } from "../sdk/js/freesky.mjs";

// A local JSON-RPC peer, with no dependency on FreeSky.app or desktop permissions.
const peer = `
  const rl = require("node:readline").createInterface({ input: process.stdin });
  const reply = (id, result) => console.log(JSON.stringify({ jsonrpc: "2.0", id, result }));
  let calls = 0;
  rl.on("line", line => {
    const { id, method, params } = JSON.parse(line);
    if (method === "initialize") {
      if (process.env.REJECT_INIT) {
        console.log(JSON.stringify({ id, error: { code: -32602, message: "bad handshake" } }));
      } else reply(id, {});
    } else if (method === "tools/call") {
      const { name, arguments: args } = params;
      const response = { pid: process.pid, calls: ++calls, name, args };
      if (name === "fail") {
        reply(id, { isError: true, content: [{ type: "text", text: '{"code":"invalidArgument","message":"bad input"}' }] });
      } else if (name === "click" || name === "list_apps" || args.app === "empty") {
        reply(id, { content: [] });
      } else if (name === "get_app_state") {
        const header = { app: args.app, pid: process.pid, diff: !args.disable_diff, screenshot: { path: "/tmp/a #1.png" } };
        reply(id, { content: [
          { type: "text", text: "<app_specific_instructions>Example</app_specific_instructions>" },
          { type: "text", text: JSON.stringify(header) },
          { type: "text", text: "0 window Fixture" },
        ] });
      } else if (name === "set_value") {
        reply(id, { content: [
          { type: "text", text: '{"ok":true}' },
          { type: "text", text: '{"return_state_error":{"code":"windowNotFound"}}' },
        ] });
      } else {
        setTimeout(() => reply(id, { content: [{ type: "text", text: JSON.stringify(response) }] }), args.delay);
      }
    }
  });
  rl.on("close", () => setTimeout(() => process.exit(0), 25));
  setTimeout(() => process.exit(2), 5000).unref();
`;

function client(t, options = {}) {
  const sdk = createFreeSky({ binary: process.execPath, args: ["-e", peer], timeoutMs: 3000, ...options });
  t.after(() => sdk.close());
  return sdk;
}

async function echo(sdk, args = {}, timeoutMs) {
  const [block] = await sdk.callTool("echo", args, timeoutMs);
  return JSON.parse(block.text);
}

test("concurrent calls share one handshake and keep out-of-order replies separate", async t => {
  const sdk = client(t);
  const [a, b] = await Promise.all([echo(sdk, { delay: 35 }), echo(sdk)]);
  assert.equal(a.pid, b.pid);
  assert.deepEqual([a.calls, b.calls], [1, 2]);
  await assert.rejects(sdk.callTool("fail"), { code: "invalidArgument", message: "bad input" });
  await assert.rejects(echo(sdk, { delay: 40 }, 10), /Timed out/);
  assert.equal((await echo(sdk, { delay: 75 })).calls, 5);
});

test("closing one process cannot reject a new connection's requests", async t => {
  const sdk = client(t);
  const { pid } = await echo(sdk);
  const waiting = assert.rejects(echo(sdk, { delay: 400 }), { code: "workerUnavailable" });
  await new Promise(resolve => setImmediate(resolve));
  const closing = sdk.close();
  const restarted = echo(sdk, { delay: 120 });
  const [, , next] = await Promise.all([closing, waiting, restarted]);
  assert.notEqual(next.pid, pid);
  assert.equal(next.calls, 1);
  assert.equal((await echo(sdk)).pid, next.pid);
});

test("initialization failure rejects all waiters and permits a clean restart", async t => {
  const sdk = client(t, { env: { REJECT_INIT: "1" } });
  await Promise.all([1, 2].map(() => assert.rejects(echo(sdk), { code: "invalidArgument" })));
  await assert.rejects(echo(sdk), { code: "invalidArgument" });
});

test("missing tool output cannot be reported as a successful action", async t => {
  const sdk = client(t);
  await assert.rejects(sdk.click({ app: "fixture" }), { code: "internalError" });
  await assert.rejects(sdk.list_apps(), { code: "internalError" });
  await assert.rejects(sdk.get_app_state({ app: "empty" }), { code: "internalError" });
});

test("state metadata survives instructions, escaped paths and a failed post-action observation", async t => {
  const sdk = client(t);
  const state = await sdk.get_app_state({ app: "fixture", disableDiff: true });
  assert.equal(state.app, "fixture");
  assert.equal(state.diff, false);
  assert.match(state.text, /0 window Fixture/);
  assert.equal(state.screenshot.url, "file:///tmp/a%20%231.png");
  const action = await sdk.set_value({ app: "fixture", element_index: 1, value: "hello", return_state: true });
  assert.deepEqual(action, { ok: true, return_state_error: { code: "windowNotFound" } });
});

test("an explicit missing binary does not fall back to another installation", async t => {
  const sdk = client(t, { binary: "/nonexistent/freesky-test/worker" });
  await assert.rejects(echo(sdk), { code: "workerUnavailable" });
  await sdk.close();
});
