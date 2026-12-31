import test from "node:test";
import assert from "node:assert/strict";
import { mobileHistoryPage } from "../src/mobile-history.js";

const turn = (id, count) => ({
  id, status: "inProgress", items: Array.from({ length: count }, (_, i) =>
    ({ id: id + i, type: "agentMessage", text: "消息 " + i })),
});
const page = (...turns) => ({ thread: { id: "a" }, turns, hasMoreBefore: true });

function restore(delta, original) {
  const { syncToken, baseToken, retained, ...result } = structuredClone(delta);
  if (retained) assert.equal(baseToken, original.syncToken);
  for (const entry of result.turns) {
    if (!retained?.[entry.id]) continue;
    const base = original.turns.find(old => old.id === entry.id);
    entry.items.unshift(...base.items.slice(0, retained[entry.id]));
  }
  return result;
}

test("mobile deltas restore partial blocks and same-ID corrections without restoring removed turns", () => {
  const base = mobileHistoryPage(page(turn("first", 49), turn("edit", 64), turn("short", 41), turn("gone", 1)));
  const next = page(turn("first", 77), turn("edit", 64), turn("short", 22), turn("new", 5));
  next.turns[1].items[30].text = "same item, revised text";
  next.turns[0].status = "completed";
  const delta = mobileHistoryPage(next, base.syncToken);
  assert.deepEqual({ ...delta.retained }, { first: 49, edit: 16, short: 16 });
  assert.deepEqual(restore(delta, base), next);
  assert.equal(base.turns[0].items.length, 49);
  const repeat = mobileHistoryPage(next, delta.syncToken);
  assert.ok(repeat.turns.every(t => t.items.length === 0));
  assert.deepEqual(restore(repeat, { ...next, syncToken: delta.syncToken }), next);
  const changes = structuredClone(next);
  changes.turns[0].items.unshift({ type: "fileChange", id: "patch" });
  changes.turns[1].items = [];
  assert.deepEqual(restore(mobileHistoryPage(changes, repeat.syncToken), { ...next, syncToken: repeat.syncToken }), changes);
});

test("expired, unknown and cross-thread tokens return complete independent pages", () => {
  const source = page(turn("shared", 17));
  const base = mobileHistoryPage(source);
  const other = { ...source, thread: { id: "b" } };
  const complete = (input, token) => {
    const { syncToken, ...actual } = mobileHistoryPage(input, token);
    assert.deepEqual(actual, input);
    assert.ok(syncToken && syncToken !== token);
  };
  complete(other, base.syncToken);
  complete(source, "controller-was-restarted");
  for (let i = 0; i < 128; i++) mobileHistoryPage(source);
  complete(source, base.syncToken);
});
