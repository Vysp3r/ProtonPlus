import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { setImmediate } from "node:timers/promises";
import vm from "node:vm";

const source = readFileSync(new URL("../dist/index.js", import.meta.url), "utf8")
  .replace(/export \{ (\w+) as default \};/, "globalThis.createPlugin = $1;");

function frontend({ loadStatus = async () => ({}), claimNotice = async () => null, toast = () => {} } = {}) {
  let now = 10_000;
  let interval;
  let opens = 0;
  const states = [];
  const callbacks = {
    get_status: loadStatus,
    open_observer: async () => String(++opens),
    observe: async (_token, _sequence, _stamp, state) => { states.push(state); return true; },
    claim_notice: claimNotice,
  };
  const steam = { UI: { GetUIMode: async () => 4 } };
  const context = vm.createContext({
    Date: { now: () => now }, setTimeout, clearTimeout,
    setInterval: callback => { interval = callback; return 1; }, clearInterval() {},
    SteamClient: steam,
    SteamUIStore: { IsAnyAppRunning: () => false, RunningApps: [] },
    SP_JSX: { jsx: (type, props) => ({ type, props }), jsxs: (type, props) => ({ type, props }) },
    SP_REACT: { useState: initial => [initial], useSyncExternalStore: (_subscribe, read) => read() },
    DFL: { staticClasses: {} },
    window: {
      __DECKY_SECRET_INTERNALS_DO_NOT_USE_OR_YOU_WILL_BE_FIRED_deckyLoaderAPIInit: {
        connect: () => ({ _version: 2, callable: name => callbacks[name] ?? (async () => null), toaster: { toast } }),
      },
    },
  });
  vm.runInContext(source, context);
  const plugin = context.createPlugin();
  return {
    steam, states, opens: () => opens, stop: () => plugin.onDismount(),
    render: () => JSON.stringify(plugin.content.type()),
    async tick() { now += 2000; interval(); await setImmediate(); },
  };
}

test("Steam lifetime events become available after plugin startup", async t => {
  const ui = frontend();
  t.after(ui.stop);
  await setImmediate();
  let registrations = 0;
  ui.steam.GameSessions = { RegisterForAppLifetimeNotifications: () => {
    registrations++;
    return { unregister() {} };
  } };
  for (let poll = 0; poll < 10; poll++) await ui.tick();
  assert.equal(registrations, 1);
  assert.equal(ui.states.at(-1), "idle");
});

test("a slow status poll can still update the panel", async t => {
  const pending = [];
  const ui = frontend({ loadStatus: () => new Promise(resolve => pending.push(resolve)) });
  t.after(ui.stop);
  await ui.tick();
  pending[0]({ error: "Fixture status received", available_updates: [] });
  await setImmediate();
  assert.match(ui.render(), /Fixture status received/);
  assert.equal(pending.length, 1);
});

test("a failed toast keeps the current Steam observer", async t => {
  let claims = 0;
  const ui = frontend({
    claimNotice: async () => ++claims === 1 ? { count: 1 } : null,
    toast: () => { throw new Error("Fixture toast failure"); },
  });
  t.after(ui.stop);
  ui.steam.GameSessions = { RegisterForAppLifetimeNotifications: () => ({ unregister() {} }) };
  for (let poll = 0; poll < 12; poll++) await ui.tick();
  assert.ok(claims > 0);
  assert.equal(ui.states.at(-1), "idle");
  assert.equal(ui.opens(), 1);
});
