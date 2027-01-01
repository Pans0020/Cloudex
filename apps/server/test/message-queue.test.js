import test from "node:test";
import assert from "node:assert/strict";
import { hash } from "node:crypto";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { MessageQueue } from "../src/message-queue.js";
import { collaborationModeParams } from "../src/collaboration-mode.js";
import { mediaAttachments } from "../src/media-attachments.js";

async function fixture(t, send, extra = {}) {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), "cloudex-queue-unit-"));
  t.after(() => fs.rm(dir, { recursive: true, force: true }));
  const calls = [];
  let busy = true;
  let turns = [];
  const options = { file: path.join(dir, "queue.json"), inspect: async () => ({ busy, turns }),
    send: async (thread, body, scope) => { calls.push([thread, body, scope]); return send ? send(thread, body, scope) : { turn: { id: body.id, status: "inProgress" } }; }, ...extra };
  const queue = new MessageQueue(options);
  return { queue, calls, options, idle: () => { busy = false; }, turns: value => { turns = value; } };
}
test("durable FIFO keeps independent attachments/modes, deduplicates retries and survives phone closure", async t => {
  const f = await fixture(t);
  const first = { id: "message-0001", message: "one", files: [{ path: "/a.png" }], collaborationMode: "plan", model: "gpt-6-sol" };
  await f.queue.add("a", first);
  await f.queue.add("a", { ...first, message: "retry must not overwrite" });
  await f.queue.add("a", { id: "message-0002", message: "two", files: [{ path: "/b.png" }], collaborationMode: "default" });
  await f.queue.tick();
  assert.equal((await f.queue.list("a")).items.length, 2);
  const restarted = new MessageQueue(f.options);
  f.idle(); await restarted.tick();
  assert.equal(f.calls.length, 1);
  assert.deepEqual(f.calls[0][1].files, first.files);
  assert.equal(f.calls[0][1].collaborationMode, "plan");
  await restarted.finish("a", "old-turn", "completed");
  await restarted.tick(); assert.equal(f.calls.length, 1);
  await restarted.finish("a", "message-0001", "completed");
  await restarted.tick();
  assert.equal(f.calls[1][1].message, "two");
  assert.equal(f.calls[1][1].collaborationMode, "default");
  await restarted.add("a", first); await restarted.tick();
  assert.equal(f.calls.length, 2, "Completed IDs remain idempotent");
});
test("timeout and restart in dispatch do not resend uncertain turns", async t => {
  const f = await fixture(t, async () => { throw new Error("transport timeout after acceptance"); });
  await f.queue.add("a", { id: "message-0001", message: "one" });
  f.idle(); await f.queue.tick(); await f.queue.tick();
  assert.equal(f.calls.length, 1);
  assert.equal((await f.queue.list("a")).items[0].status, "unconfirmed");
  await assert.rejects(f.queue.update("a", { action: "resume" }), /核对/);
  const restarted = new MessageQueue(f.options); await restarted.tick();
  assert.equal(f.calls.length, 1);
  await fs.writeFile(f.options.file, JSON.stringify({ threads: { b: { paused: false, items: [{ id: "crashed-0001", status: "dispatching", body: { message: "unknown" } }] } } }));
  const crashed = new MessageQueue(f.options); await crashed.tick();
  assert.equal((await crashed.list("b")).items[0].status, "unconfirmed");
});
test("pause, reorder, edit and failure are scoped; active messages cannot be edited", async t => {
  const f = await fixture(t);
  await f.queue.add("a", { id: "message-0001", message: "one", files: [{ path: "/a.png" }] });
  await f.queue.add("a", { id: "message-0002", message: "two" });
  await f.queue.update("a", { action: "up", id: "message-0002" });
  await f.queue.update("a", { action: "edit", id: "message-0001", message: "updated" });
  await f.queue.update("a", { action: "pause" }); f.idle(); await f.queue.tick();
  assert.equal(f.calls.length, 0);
  await f.queue.update("a", { action: "resume" }); await f.queue.tick();
  assert.equal(f.calls[0][1].id, "message-0002");
  await assert.rejects(f.queue.update("a", { action: "edit", id: "message-0002", message: "bad" }), /editable/);
  await f.queue.finish("a", "message-0002", "failed"); await f.queue.tick();
  assert.equal(f.calls.length, 1); assert.equal((await f.queue.list("a")).paused, true);
  await f.queue.add("b", { id: "message-0001", message: "other thread" }); await f.queue.tick();
  assert.equal(f.calls[1][0], "b");
});
test("the initial empty queue is older than the first enqueue even if received last", async t => {
  const f = await fixture(t);
  const before = await f.queue.list("a");
  const after = await f.queue.add("a", { id: "first-message", message: "first" });
  assert.equal(before.revision, 0);
  assert.equal(after.revision, 1);
  assert.deepEqual(before.items, []);
});
test("editing the same queued message from two devices preserves the version seen by each editor", async t => {
  const f = await fixture(t);
  const id = "message-edit-1";
  const original = "更新离线地图";
  await f.queue.add("a", { id, message: original, files: [{ path: "/a.png" }] });
  const edit = (original, message) => f.queue.update("a", {
    action: "edit", id, expectedMessageSHA256: original && hash("sha256", original), message,
  });
  const outcomes = await Promise.allSettled([edit(original, "先备份路线"), edit(original, "在 Wi-Fi 下下载")]);
  assert.equal(outcomes[0].status, "fulfilled");
  assert.equal(outcomes[1].status, "rejected");
  assert.equal(outcomes[1].reason.status, 412);
  const after = await f.queue.list("a");
  assert.equal(after.revision, outcomes[0].value.revision);
  assert.equal(after.items[0].body.message, "先备份路线");
  assert.equal(after.items[0].body.expectedMessageSHA256, undefined);
  // A repeated request with the desired value is safe even if a reply was lost.
  await edit(original, "先备份路线");
  await f.queue.add("a", { id: "message-edit-2", message: "下一步" });
  await edit("先备份路线", "备份后再下载");
  await assert.rejects(edit(null, "invalid"), { status: 422 });
  await assert.rejects(edit("先备份路线", "late"), { status: 412 });
  const saved = (await f.queue.list("a")).items[0].body;
  assert.deepEqual(saved, { id, message: "备份后再下载", files: [{ path: "/a.png" }] });
  assert.equal(f.calls.length, 0);
});
test("writer conflicts pause safely and explicit resume retries only rejected messages", async t => {
  let reject = true;
  const f = await fixture(t, async (_, body) => {
    if (reject) throw Object.assign(new Error("already has an active writer"), { status: 409 });
    return { turn: { id: body.id } };
  });
  await f.queue.add("a", { id: "message-0001", message: "one" }); f.idle(); await f.queue.tick();
  assert.equal((await f.queue.list("a")).items[0].status, "blocked");
  await f.queue.tick(); assert.equal(f.calls.length, 1);
  reject = false; await f.queue.update("a", { action: "resume" }); await f.queue.tick();
  assert.equal(f.calls.length, 2);
});
test("corrupt journal is not silently replaced", async t => {
  const f = await fixture(t); await fs.writeFile(f.options.file, "broken");
  await assert.rejects(f.queue.list("a"));
  assert.equal(await fs.readFile(f.options.file, "utf8"), "broken");
});
test("cancellation tombstones prevent a delayed enqueue, revisions reject stale snapshots", async t => {
  const f = await fixture(t);
  const cancelled = await f.queue.update("a", { action: "cancel", id: "cancelled-0001" });
  const retried = await f.queue.add("a", { id: "cancelled-0001", message: "late request" });
  assert.ok(retried.revision > cancelled.revision);
  assert.equal(retried.items[0].status, "cancelled");
  f.idle(); await f.queue.tick(); assert.equal(f.calls.length, 0);
  await assert.rejects(f.queue.update("__proto__", { action: "pause" }), /Invalid thread/);
  await f.queue.add("a", { id: "failed-00001", message: "fails" }); await f.queue.tick();
  await f.queue.finish("a", "failed-00001", "failed");
  await assert.rejects(f.queue.update("a", { action: "edit", id: "failed-00001", message: "retry" }), /只能移除/);
});
test("collaboration mode uses the real preset with explicit model and builtin instructions", () => {
  const presets = [{ name: "Plan", mode: "plan", model: "fallback" }, { name: "Default", mode: "default" }];
  assert.deepEqual(collaborationModeParams({ collaborationMode: "plan", model: "chosen", effort: "high" }, presets), {
    collaborationMode: { mode: "plan", settings: { model: "chosen", reasoning_effort: "high", developer_instructions: null } },
  });
  assert.throws(() => collaborationModeParams({ collaborationMode: "fake" }, presets));
  assert.throws(() => collaborationModeParams({ collaborationMode: "default" }, presets));
  assert.deepEqual(collaborationModeParams({}, []), {});
});
test("image artifacts use documented paths and typed MCP blocks only", () => {
  assert.equal(mediaAttachments({ type: "ImageGeneration", saved_path: "/output/a.png", result: "opaque" })[0].path, "/output/a.png");
  assert.deepEqual(mediaAttachments({ type: "imageGeneration", result: "/not-a-guaranteed-path.png" }), []);
  assert.equal(mediaAttachments({ type: "mcpToolCall", result: { content: [{ type: "image", mimeType: "image/png", data: "aGVsbG8=" }] } })[0].kind, "image");
  assert.deepEqual(mediaAttachments({ result: { content: [{ type: "text", text: "/private/secret.png" }] } }), []);
});

test("concurrent enqueue and workers never dispatch the same message twice", async t => {
  const f = await fixture(t);
  await Promise.all(Array.from({ length: 30 }, (_, i) => f.queue.add("a", { id: `concurrent-${i}`, message: `message ${i}` })));
  assert.equal((await f.queue.list("a")).items.length, 30);
  f.idle();
  await Promise.all(Array.from({ length: 20 }, () => f.queue.tick()));
  assert.equal(f.calls.length, 1);
  assert.equal(f.calls[0][1].message, "message 0");
  assert.equal((await fs.stat(f.options.file)).mode & 0o777, 0o600);
});

test("terminal notification before send reply and restart while running reconcile without replay", async t => {
  const f = await fixture(t, async (thread, body) => {
    await f.queue.finish(thread, body.id, "completed");
    f.turns([{ id: body.id, status: "completed" }]);
    return { turn: { id: body.id, status: "inProgress" } };
  });
  await f.queue.add("a", { id: "early-terminal", message: "one" });
  f.idle(); await f.queue.tick();
  const restarted = new MessageQueue(f.options);
  await restarted.tick(); await restarted.tick();
  assert.equal((await restarted.list("a")).items[0].status, "completed");
  assert.equal(f.calls.length, 1);
});

test("pause during slow inspection prevents dispatch and failed persistence keeps message unsent", async t => {
  const f = await fixture(t);
  let release;
  const inspected = new Promise(resolve => { release = resolve; });
  f.queue.inspect = () => inspected;
  await f.queue.add("a", { id: "slow-inspect", message: "one" });
  await f.queue.update("a", { action: "pause" });
  release({ busy: false }); await f.queue.tick();
  assert.equal(f.calls.length, 0);
  assert.equal((await f.queue.list("a")).items[0].status, "pending");
  f.queue.file = path.join(path.dirname(f.options.file), "blocked");
  await fs.mkdir(f.queue.file); // rename onto a directory must fail.
  await assert.rejects(f.queue.add("a", { id: "disk-failure", message: "two" }));
  assert.equal((await f.queue.list("a")).items.length, 1);
  assert.equal(f.calls.length, 0);
});

test("retrying cancellation after a lost response remains idempotent", async t => {
  const f = await fixture(t);
  await f.queue.add("a", { id: "cancel-retry", message: "one" });
  await f.queue.update("a", { action: "cancel", id: "cancel-retry" });
  const retry = await f.queue.update("a", { action: "cancel", id: "cancel-retry" });
  assert.equal(retry.items[0].status, "cancelled");
  f.idle(); await f.queue.tick(); assert.equal(f.calls.length, 0);
});

const changedDirectory = { status: 409, message: "目录已变化，请先核对原队列后继续或移除旧消息" };
const queued = { id: "directory-001", message: "original", files: [{ path: "/one.png" }] };
const nextMessage = { id: "directory-002", message: "next" };

test("directory binding is server-owned, private and requires explicit review across restarts", async t => {
  const notifications = [];
  const f = await fixture(t, null, { scope: () => "A", changed: (_, value) => notifications.push(value) });
  const initial = await f.queue.add("a", { ...queued, scope: "B", directoryScope: "B" });
  await f.queue.tick();
  assert.deepEqual(initial.items[0].body, queued);
  assert.ok(!("scope" in initial) && !("scope" in notifications[0]));
  assert.equal(JSON.parse(await fs.readFile(f.options.file, "utf8")).threads.a.scope, "A");
  notifications.length = 0;
  let inspections = 0;
  const remote = new MessageQueue({ ...f.options, scope: () => "B", inspect: async () => { inspections++; return { busy: false }; } });
  await remote.tick();
  assert.equal(remote.requiresReview("a"), true);
  assert.equal(remote.requiresReview("missing"), false);
  const retry = await remote.add("a", { ...queued, message: "retry" });
  assert.equal(retry.paused, true);
  assert.deepEqual(retry.items[0].body, queued);
  await remote.update("a", { action: "edit", id: queued.id, message: "reviewed" });
  await assert.rejects(remote.add("a", nextMessage), changedDirectory);
  await remote.kick("a");
  assert.equal(remote.requiresReview("a"), true);
  assert.equal(inspections, 0);
  assert.equal(notifications.length, 0);
  assert.equal(f.calls.length, 0);
  await remote.update("a", { action: "resume" });
  await remote.tick();
  assert.equal(remote.requiresReview("a"), false);
  assert.equal(f.calls.length, 1);
  assert.deepEqual(f.calls[0], ["a", { ...queued, message: "reviewed", clientUserMessageId: queued.id }, "B"]);
  assert.equal(JSON.parse(await fs.readFile(f.options.file, "utf8")).threads.a.scope, "B");
  assert.ok(notifications.every(snapshot => !("scope" in snapshot)));
});

test("legacy queues rebind only on a new ID after unfinished items are removed and keep manual pauses", async t => {
  const f = await fixture(t);
  for (const id of ["a", "b"]) await f.queue.add(id, queued);
  await f.queue.update("b", { action: "pause" });
  await f.queue.tick();
  f.idle();
  const legacy = JSON.parse(await fs.readFile(f.options.file, "utf8"));
  legacy.threads.a.items[0].body.scope = "remote";
  await fs.writeFile(f.options.file, JSON.stringify(legacy));
  const remote = new MessageQueue({ ...f.options, scope: () => "remote" });
  await remote.tick();
  assert.equal(f.calls.length, 0);
  for (const id of ["a", "b"]) {
    const original = await remote.list(id);
    assert.equal(original.paused, true);
    assert.deepEqual(original.items[0].body, queued);
    await remote.update(id, { action: "cancel", id: queued.id });
    await remote.add(id, queued);
    assert.equal(remote.requiresReview(id), true);
    const rebound = await remote.add(id, nextMessage);
    assert.equal(remote.requiresReview(id), false);
    assert.equal(rebound.paused, id === "b");
  }
  await remote.tick();
  assert.deepEqual(f.calls.map(([id, body]) => [id, body.id]), [["a", nextMessage.id]]);
});

test("old requests cannot mutate a queue even when a directory changes inside the serial wait", async t => {
  let scope = "A";
  const f = await fixture(t, null, { scope: () => scope });
  await f.queue.add("a", queued);
  await f.queue.tick();
  await assert.rejects(f.queue.add("a", nextMessage, "stale"), changedDirectory);
  await assert.rejects(f.queue.update("a", { action: "resume" }, "stale"), changedDirectory);
  const gate = Promise.withResolvers();
  f.queue.serial = gate.promise;
  const enqueued = f.queue.add("a", nextMessage, scope);
  const edited = f.queue.update("a", { action: "edit", id: queued.id, message: "bad edit" }, scope);
  await Promise.resolve();
  scope = "B";
  gate.resolve();
  await assert.rejects(enqueued, changedDirectory);
  await assert.rejects(edited, changedDirectory);
  const result = await f.queue.list("a");
  assert.equal(result.revision, 1);
  assert.deepEqual(result.items.map(item => item.body), [queued]);
  assert.equal(f.calls.length, 0);
});

test("a conflict during the serial wait blocks only the affected queue", async t => {
  let conflict;
  const f = await fixture(t, null, { checkDestination(id) {
    if (id === conflict) throw Object.assign(new Error("Ambiguous destination"), { status: 409 });
  } });
  await f.queue.load();
  const gate = Promise.withResolvers();
  f.queue.serial = gate.promise;
  const pending = f.queue.add("a", queued);
  const other = f.queue.add("b", queued);
  await Promise.resolve();
  conflict = "a";
  gate.resolve();
  await assert.rejects(pending, { status: 409 });
  assert.deepEqual((await f.queue.list("a")).items, []);
  assert.equal((await other).items[0].id, queued.id);
});

test("switching during inspection or after claiming prevents dispatch", async t => {
  let scope = "A";
  const started = Promise.withResolvers(), inspection = Promise.withResolvers();
  const f = await fixture(t, null, { scope: () => scope, inspect: () => { started.resolve(); return inspection.promise; } });
  await f.queue.add("a", queued);
  await started.promise;
  scope = "B";
  inspection.resolve({ busy: false });
  await f.queue.kick("a");
  assert.equal((await f.queue.list("a")).items[0].status, "pending");
  f.queue.changed = (_, value) => { if (value.items[0].status === "dispatching") scope = "C"; };
  await f.queue.update("a", { action: "resume" });
  await f.queue.kick("a");
  assert.equal(scope, "C");
  assert.equal((await f.queue.list("a")).items[0].status, "unconfirmed");
  await assert.rejects(f.queue.update("a", { action: "resume" }), /核对/);
  assert.equal(f.calls.length, 0);
});

test("a late receipt keeps its turn ID without reviving a quarantined item or broadcasting it", async t => {
  let scope = "A";
  const notifications = [];
  const started = Promise.withResolvers(), receipt = Promise.withResolvers();
  const f = await fixture(t, () => { started.resolve(); return receipt.promise; }, {
    scope: () => scope, changed: (_, value) => notifications.push(value),
  });
  f.idle();
  await f.queue.add("a", queued);
  await started.promise;
  scope = "B";
  notifications.length = 0;
  await assert.rejects(f.queue.update("a", { action: "resume" }), /核对/);
  receipt.resolve({ turn: { id: "received-late", status: "completed" } });
  await f.queue.kick("a");
  await f.queue.finish("a", "received-late", "completed");
  const restarted = new MessageQueue(f.options);
  await restarted.tick();
  const snapshot = await restarted.list("a");
  assert.equal(snapshot.paused, true);
  assert.equal(snapshot.items[0].status, "unconfirmed");
  assert.equal(snapshot.items[0].turnId, null);
  assert.equal(JSON.parse(await fs.readFile(f.options.file, "utf8")).threads.a.items[0].turnId, "received-late");
  assert.equal(notifications.length, 0);
  assert.equal(f.calls.length, 1);
});

test("running messages require review in a new directory and cannot finish against its turns", async t => {
  let scope = "A";
  const f = await fixture(t, null, { scope: () => scope });
  f.idle();
  await f.queue.add("a", queued);
  await f.queue.tick();
  scope = "B";
  const restarted = new MessageQueue(f.options);
  await restarted.finish("a", queued.id, "completed");
  await restarted.tick();
  const item = (await restarted.list("a")).items[0];
  assert.equal(item.status, "unconfirmed");
  assert.equal(item.turnId, queued.id);
  await assert.rejects(restarted.update("a", { action: "resume" }), /核对/);
  await restarted.update("a", { action: "cancel", id: queued.id });
  assert.equal((await restarted.list("a")).items[0].status, "cancelled");
  assert.equal(f.calls.length, 1);
});

test("a cancelled send cannot be revived after the queue binds to the next directory", async t => {
  let scope = "A";
  const started = Promise.withResolvers(), receipt = Promise.withResolvers();
  const f = await fixture(t, (_, body) => {
    if (body.id === nextMessage.id) return { turn: { id: "current-turn" } };
    started.resolve();
    return receipt.promise;
  }, { scope: () => scope });
  f.idle();
  await f.queue.add("a", queued);
  await started.promise;
  const worker = f.queue.kick("a");
  scope = "B";
  await f.queue.update("a", { action: "cancel", id: queued.id });
  const rebound = await f.queue.add("a", nextMessage);
  receipt.resolve({ turn: { id: "stale-turn" } });
  await worker;
  assert.deepEqual(await f.queue.list("a"), rebound);
  await f.queue.tick();
  const current = await f.queue.list("a");
  assert.equal(current.items[0].status, "cancelled");
  assert.equal(current.items[1].turnId, "current-turn");
  assert.deepEqual(f.calls.map(call => call[2]), ["A", "B"]);
});

test("an explicitly uncertain send outranks a 409 writer conflict", async t => {
  const f = await fixture(t, () => { throw Object.assign(new Error("active writer"), { status: 409, sendUnconfirmed: true }); });
  f.idle();
  await f.queue.add("a", queued);
  await f.queue.tick();
  assert.equal((await f.queue.list("a")).items[0].status, "unconfirmed");
  await assert.rejects(f.queue.update("a", { action: "resume" }), /核对/);
});

test("a queued receipt after a provider conflict stays private even in the same directory", async t => {
  const f = await fixture(t, () => {
    const error = Object.assign(new Error("Ambiguous destination"), { status: 409, sendUnconfirmed: true });
    MessageQueue.retainReceipt(error, "accepted-once");
    throw error;
  });
  f.idle();
  await f.queue.add("a", queued);
  await f.queue.kick("a");
  const stored = JSON.parse(await fs.readFile(f.options.file, "utf8")).threads.a.items[0];
  assert.equal(stored.status, "unconfirmed");
  assert.equal(stored.turnId, "accepted-once");
  const restarted = new MessageQueue(f.options);
  await restarted.tick();
  assert.equal((await restarted.list("a")).items[0].turnId, null);
  await assert.rejects(restarted.update("a", { action: "resume" }), /核对/);
  assert.equal(f.calls.length, 1);
});

test("private turn receipts survive restart but never reach snapshots, errors or a rebound queue", async t => {
  let scope = "A";
  const notifications = [];
  const error = Object.assign(new Error("directory changed"), { status: 409, sendUnconfirmed: true });
  const keys = Reflect.ownKeys(error);
  const f = await fixture(t, () => {
    scope = "B";
    notifications.length = 0;
    MessageQueue.retainReceipt(error, "private-turn");
    throw error;
  }, { scope: () => scope, changed: (_, value) => notifications.push(value) });
  f.idle();
  await f.queue.add("a", queued);
  await f.queue.kick("a");
  assert.deepEqual(Reflect.ownKeys(error), keys);
  assert.equal(notifications.length, 0);
  const original = JSON.parse(await fs.readFile(f.options.file, "utf8")).threads.a;
  assert.equal(original.scope, "A");
  assert.equal(original.items[0].status, "unconfirmed");
  assert.equal(original.items[0].turnId, "private-turn");
  const restarted = new MessageQueue(f.options);
  const snapshot = await restarted.list("a");
  assert.equal(snapshot.items[0].turnId, null);
  assert.equal(snapshot.items[0].privateTurnId, undefined);
  await assert.rejects(restarted.update("a", { action: "resume" }), /核对/);
  await restarted.update("a", { action: "cancel", id: queued.id });
  await restarted.update("a", { action: "resume" });
  assert.equal(notifications.length, 1);
  assert.doesNotMatch(JSON.stringify(notifications), /private-turn|privateTurnId/);
  assert.equal(f.calls.length, 1);
});

test("a rejected stale receipt cannot revive an item cancelled while the send was in flight", async t => {
  let scope = "A";
  const f = await fixture(t, async () => {
    scope = "B";
    await f.queue.update("a", { action: "cancel", id: queued.id });
    const error = Object.assign(new Error("directory changed"), { status: 409, sendUnconfirmed: true });
    MessageQueue.retainReceipt(error, "cancelled-turn");
    throw error;
  }, { scope: () => scope });
  f.idle();
  await f.queue.add("a", queued);
  await f.queue.kick("a");
  const item = JSON.parse(await fs.readFile(f.options.file, "utf8")).threads.a.items[0];
  assert.equal(item.status, "cancelled");
  assert.equal(item.turnId, null);
});

test("malformed or user-supplied IDs cannot become late turn receipts", async t => {
  let scope = "A";
  const f = await fixture(t, () => {
    scope = "B";
    const error = Object.assign(new Error("directory changed"), { status: 409, sendUnconfirmed: true, turnId: "forged" });
    for (const id of [null, 123, "  ", "x".repeat(201)]) MessageQueue.retainReceipt(error, id);
    throw error;
  }, { scope: () => scope });
  f.idle();
  await f.queue.add("a", queued);
  await f.queue.kick("a");
  assert.equal((await f.queue.list("a")).items[0].status, "unconfirmed");
  assert.equal(JSON.parse(await fs.readFile(f.options.file, "utf8")).threads.a.items[0].turnId, null);
});
