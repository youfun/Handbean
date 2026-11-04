import assert from "node:assert/strict";
import { ConversationActivity } from "../js/hooks/conversation_activity.js";

function style() {
  const values = new Map();
  return {
    getPropertyValue(name) { return values.get(name) || ""; },
    setProperty(name, value) { values.set(name, value); },
  };
}

function indicator(state = "running") {
  const sprite = { style: style(), dataset: {} };
  return {
    dataset: { runId: "conversation", runState: state },
    style: style(),
    sprite,
    querySelector: () => sprite,
  };
}

const callbacks = new Map();
let rafId = 0;
globalThis.performance = { now: () => 0 };
globalThis.requestAnimationFrame = callback => {
  const id = ++rafId;
  callbacks.set(id, callback);
  return id;
};
globalThis.cancelAnimationFrame = id => callbacks.delete(id);
globalThis.document = {
  hidden: false,
  addEventListener() {},
  removeEventListener() {},
};

const motion = { matches: false, addEventListener() {}, removeEventListener() {} };
globalThis.matchMedia = () => motion;

const activity = indicator();
const hook = { ...ConversationActivity, el: { querySelectorAll: () => [activity] } };
hook.mounted();
assert.equal(callbacks.size, 1, "running activity animates when motion is allowed");

motion.matches = true;
hook.onMotion();
assert.equal(callbacks.size, 0, "reduced motion stops the active animation clock");

activity.dataset.runState = "idle";
hook.updated();
activity.dataset.runState = "running";
hook.updated();
assert.equal(activity.dataset.runGrowing, "false", "reduced motion skips the appearance animation");
assert.equal(callbacks.size, 0, "reduced motion does not schedule a new animation frame");

hook.destroyed();
console.log("conversation activity: reduced-motion behavior passed");
