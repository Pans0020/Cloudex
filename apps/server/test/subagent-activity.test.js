import test, { after } from "node:test";
import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { setTimeout as delay } from "node:timers/promises";

const home = await fs.mkdtemp(path.join(os.tmpdir(), "cloudex-activity-"));
const sessions = path.join(home, "sessions");
await fs.mkdir(sessions);
after(() => fs.rm(home, { force: true, recursive: true }));
Object.assign(process.env, { AUTH_TOKEN: "isolated", CLOUDEX_AGENT_PROVIDER: "codex", CLOUDEX_HISTORY_SOURCE: "cli-local",
  CLOUDEX_ACTIVE_STALE_SECONDS: "14400",
  CODEX_HOME: home, CLOUDEX_STATE_DIR: home, CODEX_SESSIONS_DIR: sessions, CODEX_BIN: "/not-a-real-codex" });
const { CodexClient } = await import("../src/codex-client.js");
const { handle } = await import("../src/server.js");

const parent = "aaaaaaaa-aaaa-4aaa-8aaa-000000000001";
const child = "aaaaaaaa-aaaa-4aaa-8aaa-000000000002";
const target = id => path.join(sessions, "rollout-2026-12-31-" + id + ".jsonl");
const base = Date.now() - 10_000;
const line = (type, payload, offset = 0) => JSON.stringify({ timestamp: new Date(base + offset).toISOString(), type, payload }) + "\n";
const lifecycle = (type, offset, turn = "old") => line("event_msg", { type, turn_id: turn }, offset);
const activityRecord = (kind, offset) => line("event_msg", { type: "item_completed",
  item: { type: "SubAgentActivity", kind, agent_thread_id: child } }, offset);
const req = { method: "GET", headers: { authorization: "Bearer isolated" } };
async function open(route) {
  const res = new EventEmitter();
  res.chunks = [];
  res.writeHead = status => assert.equal(status, 200);
  res.write = res.end = chunk => res.chunks.push(chunk);
  await handle(req, res, new URL("http://localhost/api/" + route));
  return res;
}
const read = async route => JSON.parse((await open(route)).chunks.join(""));
const projectChild = async () => (await read("projects")).data[0].threads[0].subagents[0];
const state = async () => (await projectChild()).agentStatus;

test("mobile snapshots reconcile live child events with newer JSONL, failures, expiry and disconnect", async t => {
  let peer;
  let now = Date.now();
  t.mock.method(Date, "now", () => now);
  t.mock.method(CodexClient.prototype, "listModels", async function () { peer = this; return { data: [] }; });
  await open("models");
  await fs.writeFile(target(parent), line("session_meta", { id: parent }) + lifecycle("task_complete", 100));
  await fs.writeFile(target(child), line("session_meta", { id: child, parent_thread_id: parent }) + lifecycle("task_complete", 200));
  const stream = await open("events?view=mobile");
  const waitFor = async status => {
    for (let i = 0; i < 100; i++) {
      const snapshot = stream.chunks.findLast(chunk => chunk.includes("event: threads/changed"));
      if (snapshot && JSON.parse(snapshot.match(/data: (.*)/)[1]).projects[0].threads[0].subagents[0].agentStatus === status) return;
      await delay(15);
    }
    assert.fail("mobile snapshot never observed " + status);
  };
  const emit = (item, offset) => peer.emit("notification", { method: "item/completed", params: {
    threadId: parent, completedAtMs: base + offset, item,
  } });
  const activity = (kind, offset) => emit({ type: "subAgentActivity", agentThreadId: child, kind }, offset);
  try {
    await waitFor("completed");
    activity("started", 500);
    await waitFor("active");
    emit({ type: "collabAgentToolCall", agentsStates: { [child]: { status: "errored", message: "PRIVATE" } } }, 900);
    await waitFor("failed");
    activity("completed", 1000);
    activity("started", 800);
    assert.equal(await state(), "failed", "a generic completion and an older start do not erase a failure");
    await fs.appendFile(target(child), lifecycle("task_started", 1200, "new"));
    assert.equal(await state(), "active");
    activity("interrupted", 1300);
    await waitFor("interrupted");
    assert.doesNotMatch(stream.chunks.join(""), /PRIVATE/);
    now += 61_000;
    assert.equal(await state(), "active", "expired evidence yields to the local record");
    activity("completed", 1400);
    assert.equal(await state(), "completed");
    peer.emit("disconnected");
    assert.equal(await state(), "active");
  } finally {
    stream.emit("close");
    await delay(150);
  }
});

test("a persisted parent can close a stale active child without hiding its next turn", async () => {
  const check = async (status, expected) => {
    const detail = (await read("threads/" + child + "?view=compact")).thread;
    const list = (await read("threads")).data[0].subagents[0];
    const project = await projectChild();
    for (const agent of [list, project, detail]) {
      assert.equal(agent.agentStatus, expected);
      assert.equal(agent.status.type, status);
      assert.equal(agent.canAcceptDirectInput, false);
    }
  };
  await fs.writeFile(target(parent), line("session_meta", { id: parent }) + activityRecord("completed", 100));
  await fs.writeFile(target(child), line("session_meta", { id: child, parent_thread_id: parent }) + lifecycle("task_started", 200));
  await check("active", "active");
  await fs.appendFile(target(parent), activityRecord("completed", 300));
  await read("projects");
  await check("idle", "completed");
  await fs.appendFile(target(child), lifecycle("task_started", 400, "new"));
  await check("active", "active");
  await fs.appendFile(target(parent), activityRecord("interrupted", 500));
  await read("projects");
  await check("idle", "interrupted");
});

test("persisted activity ignores older or unknown events and a generic completion after failure", async () => {
  const collab = (status, offset) => line("event_msg", { type: "item_completed",
    item: { type: "CollabAgentToolCall", agents_states: { [child]: { status } } } }, offset);
  await fs.writeFile(target(child), line("session_meta", { id: child, parent_thread_id: parent }) + lifecycle("task_started", 100));
  await fs.writeFile(target(parent), line("session_meta", { id: parent }) + collab("errored", 300) + activityRecord("completed", 400));
  assert.equal(await state(), "failed");
  await fs.appendFile(target(parent), activityRecord("started", 200) + collab("notFound", 500) + activityRecord("interacted", 600));
  assert.equal(await state(), "failed");
  await fs.appendFile(target(parent), activityRecord("started", 700));
  assert.equal(await state(), "active");
  const completion = activityRecord("completed", 800);
  const split = completion.indexOf('"item":');
  await fs.appendFile(target(parent), completion.slice(0, split));
  assert.equal(await state(), "active");
  await fs.appendFile(target(parent), completion.slice(split));
  assert.equal(await state(), "completed");
});

test("a whole-second completion retains the millisecond order of the recorded turn", async () => {
  const second = Math.floor(base / 1000) + 1;
  const offset = second * 1000 - base;
  await fs.writeFile(target(parent), line("session_meta", { id: parent }) + activityRecord("started", offset + 150));
  for (const [type, expected] of [["task_complete", "completed"], ["turn_aborted", "interrupted"]]) {
    await fs.writeFile(target(child), line("session_meta", { id: child, parent_thread_id: parent })
      + lifecycle("task_started", offset + 100)
      + line("event_msg", { type, turn_id: "old", completed_at: second }, offset + 300));
    assert.equal(await state(), expected);
  }
});

test("a new parent-observed run can finish after an earlier failure, but cannot mask its own failure", async () => {
  const failure = offset => line("event_msg", { type: "task_complete", turn_id: "turn-" + offset,
    error: { message: "fixture" } }, offset);
  await fs.writeFile(target(child), line("session_meta", { id: child, parent_thread_id: parent }) + failure(100));
  await fs.writeFile(target(parent), line("session_meta", { id: parent })
    + activityRecord("started", 200) + activityRecord("completed", 400) + activityRecord("completed", 500));
  assert.equal(await state(), "completed");
  await fs.appendFile(target(child), failure(300));
  assert.equal(await state(), "failed");
});

test("an old parent start cannot keep an abandoned rollout running indefinitely", async t => {
  let now = Date.now();
  t.mock.method(Date, "now", () => now);
  await fs.writeFile(target(child), line("session_meta", { id: child, parent_thread_id: parent }) + lifecycle("task_started", 100));
  await fs.writeFile(target(parent), line("session_meta", { id: parent }) + activityRecord("started", 200));
  assert.equal(await state(), "active");
  now += 12 * 60 * 60 * 1000;
  assert.equal(await state(), "unknown");
  await fs.appendFile(target(parent), activityRecord("completed", 300));
  assert.equal(await state(), "completed");
});
