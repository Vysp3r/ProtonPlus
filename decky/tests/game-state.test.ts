import { strict as assert } from "node:assert";
import { test } from "node:test";
import { GameActivity } from "../src/game-state.ts";

const ready = { local_per_client_data: { display_status: 11 } };
const running = { local_per_client_data: { display_status: 4 } };

test("empty snapshot requires continuous live Steam evidence after startup and resume", () => {
  const state = new GameActivity();
  for (let now = 0; now < 16_000; now += 2_000) {
    assert.equal(state.sample(now, true, true, false, []), "unknown");
  }
  assert.equal(state.sample(16_000, true, true, false, [ready]), "idle");
  assert.equal(state.sample(60_000, true, true, false, []), "unknown");
  assert.equal(state.sample(62_000, false, true, false, []), "unknown");
  assert.equal(state.sample(64_000, true, false, false, []), "unknown");
  assert.equal(state.sample(66_000, true, true, undefined, []), "unknown");
  assert.equal(state.sample(68_000, true, true, false, undefined), "unknown");
});

test("lifetime events track native, Proton and anonymous shortcut instances concurrently", () => {
  const state = new GameActivity();
  assert.equal(state.lifetime({ bRunning: true, unAppID: 42, nInstanceID: 1 }), "playing");
  assert.equal(state.lifetime({ bRunning: true, unAppID: 77, nInstanceID: 1 }), "playing");
  assert.equal(state.lifetime({ bRunning: true, unAppID: 0, nInstanceID: 9 }), "playing");
  assert.equal(state.lifetime({ bRunning: true, unAppID: 0, nInstanceID: 10 }), "playing");
  assert.equal(state.lifetime({ bRunning: false, unAppID: 42, nInstanceID: 1 }), "playing");
  assert.equal(state.lifetime({ bRunning: false, unAppID: 77, nInstanceID: 1 }), "playing");
  assert.equal(state.lifetime({ bRunning: false, unAppID: 0, nInstanceID: 9 }), "playing");
  assert.equal(state.sample(0, true, true, false, []), "playing");
  assert.equal(state.lifetime({ bRunning: false, unAppID: 0, nInstanceID: 10 }), "unknown");
  assert.equal(state.sample(2_000, true, true, false, [running]), "playing");
  assert.equal(state.sample(4_000, true, true, false, [null]), "playing");
  assert.equal(state.sample(6_000, true, true, true, []), "playing");
});

test("corroborated idle clears a launch whose exit was missed during suspend", () => {
  const state = new GameActivity();
  state.lifetime({ bRunning: true, unAppID: 42, nInstanceID: 1 });
  assert.equal(state.sample(0, true, true, true, [running]), "playing");
  for (let now = 60_000; now < 76_000; now += 2_000) {
    assert.equal(state.sample(now, true, true, false, []), "playing");
  }
  assert.equal(state.sample(76_000, true, true, false, []), "idle");
});

test("mistyped shortcut lifetime event invalidates previous idle evidence", () => {
  const state = new GameActivity();
  for (let now = 0; now <= 16_000; now += 2_000) state.sample(now, true, true, false, []);
  assert.equal(state.lifetime({ bRunning: true, unAppID: 0 }), "unknown");
  assert.equal(state.sample(18_000, true, true, false, []), "unknown");
});
