#!/usr/bin/env node
import assert from "node:assert/strict";
import { createFreeSky, FreeSkyError, sky } from "../sdk/js/freesky.mjs";

let passed = 0;

function check(name, fn) {
  return Promise.resolve()
    .then(fn)
    .then(() => {
      passed += 1;
      console.log(`PASS ${name}`);
    });
}

async function main() {
  const client = process.env.FREESKY_BIN ? createFreeSky({ binary: process.env.FREESKY_BIN }) : sky;
  try {
    await check("target is mac", () => {
      assert.equal(client.target, "mac");
    });

    await check("list_apps returns running-first entries with displayName & isRunning", async () => {
      const apps = await client.list_apps();
      assert.ok(Array.isArray(apps) && apps.length > 0, "expected non-empty app list");
      const firstNotRunning = apps.findIndex((a) => !a.isRunning);
      if (firstNotRunning !== -1) {
        assert.ok(apps.slice(firstNotRunning).every((a) => !a.isRunning), "expected running apps sorted first");
      }
      for (const app of apps.slice(0, 10)) {
        assert.equal(typeof app.id, "string");
        assert.equal(typeof app.displayName, "string");
        assert.equal(typeof app.isRunning, "boolean");
      }
    });

    await check("list_apps({ include_installed: false }) returns only running apps", async () => {
      const running = await client.list_apps({ include_installed: false });
      assert.ok(running.length > 0 && running.every((a) => a.isRunning === true));
    });

    await check("get_app_state 1st call returns full tree + valid PNG data URL", async () => {
      const state = await client.get_app_state({ app: "com.apple.finder" });
      assert.equal(state.diff, false);
      assert.ok(typeof state.text === "string" && state.text.length > 0);
      if (state.screenshot) {
        assert.ok(state.screenshot.url.startsWith("data:image/png;base64,"));
        const raw = Buffer.from(state.screenshot.data, "base64");
        assert.equal(raw.subarray(0, 4).toString("hex"), "89504e47");
      }
    });

    await check("get_app_state 2nd call defaults to incremental diff", async () => {
      const state = await client.get_app_state({ app: "com.apple.finder" });
      assert.equal(state.diff, true);
    });

    await check("get_app_state({ disableDiff: true }) returns full tree", async () => {
      const state = await client.get_app_state({ app: "com.apple.finder", disableDiff: true });
      assert.equal(state.diff, false);
      assert.ok(state.text.length > 0);
    });

    await check("denied app throws FreeSkyError(appNotAllowed)", async () => {
      await assert.rejects(
        () => client.get_app_state({ app: "com.apple.loginwindow" }),
        (err) => err instanceof FreeSkyError && err.code === "appNotAllowed",
      );
    });

    await check("invalid scroll direction throws FreeSkyError(invalidArgument)", async () => {
      await assert.rejects(
        () => client.scroll({ app: "com.apple.finder", direction: "sideways" }),
        (err) => err instanceof FreeSkyError && err.code === "invalidArgument",
      );
    });
  } finally {
    await client.close();
  }
  console.log(`All ${passed} JS SDK checks passed.`);
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
