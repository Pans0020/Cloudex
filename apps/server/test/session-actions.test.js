import test, { after, beforeEach } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { Readable } from "node:stream";
import { EventEmitter } from "node:events";

const home = await fs.mkdtemp(path.join(os.tmpdir(), "cloudex-session-actions-"));
const sessions = path.join(home, "sessions");
const archived = path.join(home, "archived_sessions");
await Promise.all([sessions, archived].map(dir => fs.mkdir(dir)));
after(() => fs.rm(home, { recursive: true, force: true }));
Object.assign(process.env, { CODEX_HOME: home, CODEX_SESSIONS_DIR: sessions, CODEX_ARCHIVED_SESSIONS_DIR: archived,
  CLOUDEX_STATE_DIR: path.join(home, "state"), AUTH_TOKEN: "actions-only", CLOUDEX_AGENT_PROVIDER: "codex",
  QWEN_SESSIONS_DIR: path.join(home, "qwen"), CLAUDE_SESSIONS_DIR: path.join(home, "claude"),
  CLOUDEX_HISTORY_SOURCE: "cli-local", CODEX_BIN: "/not-a-real-codex" });
const { config } = await import("../src/config.js");
const { CodexClient, CodexError } = await import("../src/codex-client.js");
const { archiveCliThread, readArchiveSet } = await import("../src/cli-sessions.js");
const { handle, errorResponse, notifyHistoryChanged } = await import("../src/server.js");

beforeEach(async t => {
  config.historySource = "cli-local";
  config.providers = ["codex"];
  t.mock.method(CodexClient.prototype, "connectWithRetry", async () => { throw new Error("No real Codex connections"); });
  if (process.platform === "win32") {
    config.historySource = "api-only";
    const mock = t.mock.method(CodexClient.prototype, "listModels", async function() { this.socket = { closed: false }; return { data: [] }; });
    await request("models");
    mock.mock.restore();
    config.historySource = "cli-local";
  }
});

const id = n => "11000000-0000-4000-8000-" + String(n).padStart(12, "0");
const file = (n, dir = sessions) => path.join(dir, "rollout-2026-12-31-" + id(n) + ".jsonl");
const row = (n, extra = {}) => ({ id: id(n), cwd: "/example", thread_source: "user", ...extra });
const create = (n, extra, dir) => fs.writeFile(file(n, dir), JSON.stringify({
  timestamp: new Date().toISOString(), type: "session_meta", payload: row(n, extra),
}) + "\n");

async function request(path, payload, status = 200, authenticated = true) {
  const req = Readable.from(payload ? [JSON.stringify(payload)] : []);
  req.method = payload ? "POST" : "GET";
  req.headers = authenticated ? { authorization: "Bearer actions-only" } : {};
  const res = {
    writeHead(status) { this.status = status; },
    end(data) { this.data = JSON.parse(data); },
  };
  await handle(req, res, new URL("http://localhost/api/" + path)).catch(error => errorResponse(res, error));
  assert.equal(res.status, status, JSON.stringify(res.data));
  return res.data;
}
const route = (n, action) => "threads/" + id(n) + "/" + action;

async function replay(n, cursor) {
  const stream = new EventEmitter();
  stream.writeHead = () => {};
  let events = "";
  stream.write = chunk => { events += chunk; };
  try {
    const headers = { authorization: "Bearer actions-only", "last-event-id": cursor };
    await handle({ method: "GET", headers }, stream, new URL("http://localhost/api/" + route(n, "stream")));
    return events;
  } finally { stream.emit("close"); }
}

const goal = { threadId: id(17), objective: "Check mobile history", status: "active",
  tokensUsed: 1302, timeUsedSeconds: 48, tokenBudget: 8000, createdAt: 1000, updatedAt: 1048 };

test("a live removal updates the open branch and both search surfaces before the source file catches up", async t => {
  let peer;
  t.mock.method(CodexClient.prototype, "listModels", async function() { peer = this; return { data: [] }; });
  await request("models");
  const line = (type, payload) => JSON.stringify({ type, timestamp: "2026-12-30T10:00:00Z", payload }) + "\n";
  const original = line("session_meta", row(31)) +
    line("event_msg", { type: "task_started", turn_id: "old" }) +
    line("event_msg", { type: "user_message", turn_id: "old", message: "Question" }) +
    line("event_msg", { type: "item_completed", turn_id: "old",
      item: { id: "retired", type: "AgentMessage", phase: "final_answer", text: "OldReply" } }) +
    line("event_msg", { type: "task_complete", turn_id: "old" });
  await fs.writeFile(file(31), original);
  await fs.writeFile(file(32), line("session_meta", row(32, { forked_from_id: id(31),
    history_base: { thread_id: id(31), end_ordinal_exclusive: 5, end_byte_offset: Buffer.byteLength(original) } })) +
    line("event_msg", { type: "user_message", turn_id: "new", message: "Own" }) +
    line("event_msg", { type: "task_complete", turn_id: "new" }));
  const branch = "threads/" + id(32);
  const initial = await request(branch + "?view=compact&sync=1");
  assert.equal(initial.turns[0].items[1].text, "OldReply");
  const search = "search/messages?q=oldreply";
  assert.equal((await request(search)).data.length, 2);
  const stream = new EventEmitter();
  stream.writeHead = () => {};
  let events = "";
  stream.write = value => { events += value; };
  t.after(() => stream.emit("close"));
  await handle({ method: "GET", headers: { authorization: "Bearer actions-only" } }, stream,
    new URL("http://localhost/api/" + branch + "/stream?view=mobile"));
  const branchEvent = (itemId, delta) => peer.emit("notification", { method: "item/agentMessage/delta",
    params: { threadId: id(32), turnId: "old", itemId, delta } });
  branchEvent("visible", "Keep this");
  const cursor = events.match(/id: ([^\n]+)/)[1];
  branchEvent("retired", "OldReply");
  assert.match(events, /OldReply/);
  events = "";
  peer.emit("notification", { method: "item/removed", params: { threadId: id(31), turnId: "old", itemId: "retired" } });
  assert.match(events, /history\/changed/);
  assert.ok(events.includes(id(32)) && !events.includes(id(31)));
  branchEvent("retired", "OldReply");
  assert.doesNotMatch(events, /OldReply/);
  const resumed = await replay(32, cursor);
  assert.match(resumed, /history\/changed/);
  assert.doesNotMatch(resumed, /OldReply|Keep this|replay-gap/);
  const cold = await replay(32);
  assert.doesNotMatch(cold, /OldReply/);
  assert.match(cold, /Keep this/);
  const next = await request(branch + "?view=compact&sync=1&base=" + initial.syncToken);
  assert.ok(initial.thread.inheritedRevision && next.thread.inheritedRevision !== initial.thread.inheritedRevision);
  assert.deepEqual(next.turns[0].items.map(item => item.type), ["userMessage"]);
  assert.equal(next.retained?.old, undefined);
  assert.deepEqual((await request(branch + "/message-index?q=OldReply")).data, []);
  assert.deepEqual((await request(search)).data, []);

  // More activity than both replay limits, with the source file still unchanged.
  for (let i = 0; i < 251; i++) {
    peer.emit("notification", { method: "item/removed", params: { threadId: id(31), itemId: "later-" + i } });
  }
  const afterItemLimit = await request(branch + "/turns/old");
  assert.deepEqual(afterItemLimit.turn.items.map(item => item.type), ["userMessage"]);
  const stable = await request(branch + "?view=compact");
  await create(1032);
  for (let i = 0; i < 33; i++) {
    peer.emit("notification", { method: "item/started", params: { threadId: id(1000 + i), item: { type: "agentMessage", id: "retired", text: "Independent" } } });
  }
  peer.emit("disconnected");
  peer.emit("notification", { method: "item/agentMessage/delta", params: { threadId: id(31), itemId: "retired", delta: "OldReply" } });
  branchEvent("retired", "OldReply");
  assert.doesNotMatch(await replay(31), /OldReply/);
  assert.doesNotMatch(await replay(32), /OldReply/);
  assert.match(await replay(1032), /Independent/);
  const later = await request(branch + "?view=compact");
  assert.equal(later.thread.inheritedRevision, stable.thread.inheritedRevision);
  assert.deepEqual(later.turns[0].items.map(item => item.type), ["userMessage"]);
  assert.deepEqual((await request("threads/" + id(31))).turns[0].items.map(item => item.type), ["userMessage"]);
  assert.deepEqual((await request(branch + "/message-index?q=OldReply")).data, []);
  assert.deepEqual((await request(search)).data, []);
  peer.emit("notification", { method: "account/updated", params: {} });
  assert.equal((await request(search)).data.length, 2);
  assert.doesNotMatch(await replay(1032), /Independent/);
});

test("a cold fork replay and old pages honor scoped removals across gaps without hiding reused IDs", async t => {
  let peer;
  t.mock.method(CodexClient.prototype, "listModels", async function() { peer = this; return { data: [] }; });
  await request("models");
  const line = (type, payload) => JSON.stringify({ type, timestamp: "2026-12-30T10:00:00Z", payload }) + "\n";
  const turn = (turn_id, text) => line("event_msg", { type: "task_started", turn_id }) +
    line("event_msg", { type: "user_message", turn_id, message: "Question " + turn_id }) +
    line("event_msg", { type: "item_completed", turn_id, item: { type: "AgentMessage", id: "answer", text } }) +
    line("event_msg", { type: "item_completed", turn_id, item: { type: "ImageView", id: "pic", path: "/example/" + turn_id + ".png" } }) +
    line("event_msg", { type: "task_complete", turn_id });
  const prefix = line("session_meta", row(33)) + turn("first", "RetiredLabel") + turn("second", "KeepLabel");
  await fs.writeFile(file(33), prefix + Array.from({ length: 13 }, (_, i) => turn("tail" + i, "Later")).join(""));
  await fs.writeFile(file(34), line("session_meta", row(34, { forked_from_id: id(33),
    history_base: { thread_id: id(33), end_ordinal_exclusive: 11, end_byte_offset: Buffer.byteLength(prefix) } })) + turn("own", "OwnLabel"));
  const emit = (n, turnId, method, fields) => peer.emit("notification", { method, params: { threadId: id(n), turnId, ...fields } });
  const page = "threads/" + id(33) + "?view=compact&sync=1";
  const original = await request(page);
  assert.equal(original.hasMoreBefore, true);
  assert.equal(original.thread.inheritedRevision, undefined);
  for (const [tid, delta] of [["first", "RetiredLabel"], ["second", "KeepLabel"], ["own", "OwnLabel"]]) {
    emit(34, tid, "item/agentMessage/delta", { itemId: "answer", delta });
    emit(34, tid, "item/completed", { item: { type: "imageView", id: "pic", path: "/example/" + tid + ".png" } });
  }
  emit(33, "first", "item/removed", { itemId: "answer" });
  emit(33, "first", "item/removed", { itemId: "pic" });
  const cold = await replay(34);
  assert.doesNotMatch(cold, /RetiredLabel|first\.png/);
  for (const keep of ["KeepLabel", "OwnLabel", "second.png", "own.png"]) assert.ok(cold.includes(keep), keep);
  for (let i = 0; i < 33; i++) emit(2000 + i, "new", "item/started", { item: { type: "agentMessage", id: "x" } });
  assert.match(await replay(33, "lost"), /replay-gap/);
  const latest = await request(page);
  assert.deepEqual(latest.turns, original.turns);
  assert.ok(latest.thread.inheritedRevision);
  const old = await request(route(33, "turns/first"));
  assert.deepEqual(old.turn.items.map(item => item.type), ["userMessage"]);
  const second = await request(route(33, "turns/second"));
  assert.deepEqual(second.turn.items.map(item => item.type), ["userMessage", "agentMessage", "imageArtifact"]);
  assert.deepEqual((await request("threads/" + id(34))).turns.map(turn => turn.items.length), [1, 3, 3]);
  assert.deepEqual((await request("search/messages?q=RetiredLabel")).data, []);
  assert.equal((await request("search/messages?q=KeepLabel")).data.length, 2);
  const repeated = (await request("search/messages?q=Later")).data.filter(hit => hit.threadId === id(33));
  assert.equal(repeated.length, 13);
  assert.equal(new Set(repeated.map(hit => hit.id)).size, 13);
  emit(33, undefined, "item/removed", { itemId: "answer" });
  assert.deepEqual((await request("search/messages?q=KeepLabel")).data, []);
  peer.emit("notification", { method: "account/updated", params: {} });
});

test("a late file-only removal invalidates a paged branch without changing it on ordinary appends", { timeout: 5000 }, async t => {
  const line = (type, payload) => JSON.stringify({ type, timestamp: "2026-12-30T10:00:00Z", payload }) + "\n";
  const turn = id => line("event_msg", { type: "task_started", turn_id: id }) +
    line("event_msg", { type: "user_message", turn_id: id, message: "Prompt " + id }) +
    line("event_msg", { type: "task_complete", turn_id: id });
  const reply = moderation => line("event_msg", { type: "item_completed", turn_id: "inherited",
    item: { id: "retired-file", type: "AgentMessage", phase: "final_answer", text: "RetiredResponse", moderation } });
  const source = line("session_meta", row(35)) + turn("inherited") + reply();
  const child = line("session_meta", row(36, { forked_from_id: id(35),
    history_base: { thread_id: id(35), end_ordinal_exclusive: 5, end_byte_offset: Buffer.byteLength(source) } }));
  await fs.writeFile(file(35), source);
  await fs.writeFile(file(36), child + Array.from({ length: 13 }, (_, i) => turn("own" + i)).join(""));
  const branch = "threads/" + id(36);
  const initial = await request(branch + "?view=compact");
  assert.equal(initial.nextBefore, "own1");
  const firstPage = branch + "?view=compact&before=own1";
  assert.equal((await request(firstPage)).turns[0].items[1].text, "RetiredResponse");
  const stream = new EventEmitter();
  stream.writeHead = () => {};
  const notice = Promise.withResolvers();
  let events = "";
  stream.write = value => { events += value; if (value.includes("history/changed")) notice.resolve(); };
  t.after(() => stream.emit("close"));
  await handle({ method: "GET", headers: { authorization: "Bearer actions-only" } }, stream,
    new URL("http://localhost/api/" + branch + "/stream?view=mobile"));
  events = "";
  await fs.appendFile(file(35), turn("not inherited"));
  assert.equal((await request(branch)).thread.inheritedRevision, initial.thread.inheritedRevision);
  const sourcePage = "threads/" + id(35) + "?view=compact&limit=1";
  const oldSource = await request(sourcePage);
  await fs.appendFile(file(35), reply({ display: { mode: "hide" } }));
  notifyHistoryChanged(file(35));
  await notice.promise;
  assert.ok(events.includes(id(36)) && !events.includes(id(35)) && !events.includes("RetiredResponse"));
  const next = await request(branch + "?view=compact");
  const newSource = await request(sourcePage);
  assert.deepEqual(newSource.turns, oldSource.turns);
  assert.ok(newSource.thread.inheritedRevision && newSource.thread.inheritedRevision !== oldSource.thread.inheritedRevision);
  assert.ok(initial.thread.inheritedRevision && next.thread.inheritedRevision !== initial.thread.inheritedRevision);
  assert.deepEqual(next.turns, initial.turns);
  assert.equal((await request(firstPage)).turns[0].items.length, 1);
  assert.deepEqual((await request(branch + "/message-index?q=RetiredResponse")).data, []);
  await fs.rename(file(35), file(35) + ".moved");
  await request(branch + "?before=inherited", null, 409);
  await fs.rename(file(35) + ".moved", file(35));
});

test("goal inspection reads one account-scoped index row and the goal only, never resumes or writes", async t => {
  let result = { goal: null };
  const methods = [];
  t.mock.method(CodexClient.prototype, "request", async (method, params) => {
    methods.push(method);
    if (method === "thread/list") {
      assert.deepEqual(params.includedThreadIds, [id(17)]);
      assert.equal(params.currentAccountOnly, true);
      assert.equal(params.archived, false);
      assert.equal(params.limit, 1);
      return { data: [row(17, { status: { type: "notLoaded" } })] };
    }
    assert.equal(method, "thread/goal/get");
    assert.deepEqual(params, { threadId: id(17) });
    return result;
  });
  const url = route(17, "goal");
  assert.equal((await request("health")).threadGoal, true);
  await request(url, null, 401, false);
  await request("threads/a%2Fb/goal", null, 422);
  await request(url, { objective: "no" }, 404);
  assert.deepEqual(methods, []);
  assert.deepEqual(await request(url), { goal: null });
  for (const status of ["active", "paused", "blocked", "usageLimited", "budgetLimited", "complete"]) {
    const expected = { ...goal, status, tokenBudget: status === "paused" ? null : goal.tokenBudget };
    result = { goal: { ...expected, internal: "private" }, turns: ["private"] };
    assert.deepEqual(await request(url), { goal: expected });
  }
  assert.deepEqual(methods, Array(7).fill(["thread/list", "thread/goal/get"]).flat());
});

test("goal responses fail closed on mismatched identities, invisible threads and account changes", async t => {
  const url = route(17, "goal");
  let rows;
  let result;
  let switchOn;
  let gets = 0;
  t.mock.method(CodexClient.prototype, "request", async function(method) {
    if (method === switchOn) this.emit("notification", { method: "account/updated", params: {} });
    if (method === "thread/list") return { data: rows };
    assert.equal(method, "thread/goal/get");
    gets++;
    return result;
  });
  for (const [thread, status] of [
    [null, 409], [row(18), 409], [row(17, { parentThreadId: id(18) }), 403],
    [row(17, { attachedToThreadId: id(18) }), 403], [row(17, { cwd: os.tmpdir() }), 403],
  ]) {
    rows = thread ? [thread] : [];
    await request(url, null, status);
  }
  rows = [row(17)];
  switchOn = "thread/list";
  await request(url, null, 409);
  assert.equal(gets, 0);
  switchOn = "thread/goal/get";
  result = { goal };
  await request(url, null, 409);
  switchOn = null;
  for (const invalid of [{ ...goal, threadId: id(18) }, { ...goal, tokensUsed: -1 }, { ...goal, tokenBudget: "8" }]) {
    result = { goal: invalid };
    const data = await request(url, null, 502);
    assert.ok(!JSON.stringify(data).includes(goal.objective));
  }
  config.providers = ["qwen"];
  assert.equal((await request("health")).threadGoal, false);
  await request(url, null, 501);
});

test("an unsupported goal method disables only that action for the current peer", async t => {
  let peer;
  const methods = [];
  t.mock.method(CodexClient.prototype, "request", async function(method) {
    peer = this;
    methods.push(method);
    if (method === "thread/list") return { data: [row(17)] };
    throw new CodexError("Method not found", { error: { code: -32601 } });
  });
  await request(route(17, "goal"), null, 501);
  const health = await request("health");
  assert.equal(health.threadGoal, false);
  assert.equal(health.threadRename, true);
  await request(route(17, "goal"), null, 501);
  assert.deepEqual(methods, ["thread/list", "thread/goal/get"]);
  peer.emit("disconnected");
  assert.equal((await request("health")).threadGoal, true);
});

test("mobile goal events are scoped, projected and replayed without leaking another conversation", async t => {
  let peer;
  t.mock.method(CodexClient.prototype, "listModels", async function() { peer = this; return { data: [] }; });
  await request("models");
  const open = async () => {
    const stream = new EventEmitter();
    const events = [];
    stream.writeHead = () => {};
    stream.write = value => {
      if (value.includes("event: notification")) events.push(JSON.parse(value.split("data: ")[1]));
    };
    await handle({ method: "GET", headers: { authorization: "Bearer actions-only" } }, stream,
      new URL("http://localhost/api/" + route(17, "stream?view=mobile")));
    t.after(() => stream.emit("close"));
    return events;
  };
  const events = await open();
  const updated = "thread/goal/updated";
  const cleared = "thread/goal/cleared";
  const send = (method, params) => peer.emit("notification", { method, params });
  send(updated, { threadId: id(17), goal: { ...goal, threadId: id(18) } });
  send(updated, { threadId: id(18), goal: { ...goal, threadId: id(18) } });
  send(updated, { thread: row(17), goal });
  send(updated, { threadId: id(17), turnId: null, goal: { ...goal, internal: "private" }, extra: "private" });
  send(cleared, { threadId: id(17), extra: "private" });
  assert.deepEqual(events, [
    { method: updated, params: { threadId: id(17), turnId: null, goal } },
    { method: cleared, params: { threadId: id(17) } },
  ]);
  assert.deepEqual(await open(), events);
});

test("rename validates titles and identities, writes once through Codex and reads back the new title", async t => {
  await create(1);
  const index = path.join(home, "session_index.jsonl");
  await fs.writeFile(index, JSON.stringify({ id: id(1), thread_name: "Old" }) + "\n");
  const writes = [];
  t.mock.method(CodexClient.prototype, "request", async function(method, params) {
    if (method === "thread/read") return { thread: row(1) };
    if (method === "thread/list") {
      assert.equal(params.archived, false);
      assert.equal(params.currentAccountOnly, true);
      assert.deepEqual(params.includedThreadIds, [id(1)]);
      return { data: [row(1)] };
    }
    writes.push({ method, params });
    this.emit("notification", { method: "thread/name/updated", params: { threadId: id(1), threadName: params.name } });
    await fs.appendFile(index, JSON.stringify({ id: id(1), thread_name: params.name }) + "\n");
    return {};
  });
  const health = await request("health");
  assert.equal(health.threadRename, true);
  assert.equal(health.threadUnarchive, true);
  const rename = route(1, "rename");
  await request(rename, { name: "unauthenticated" }, 401, false);
  for (const name of [null, 42, {}, "", " \n ", "\u200b", "a\nb", "a\u2028b", "\ud801", "\u202eabc", "🌈".repeat(201)]) {
    await request(rename, { name }, 422);
  }
  await request("threads/a%2Fb/rename", { name: "no" }, 422);
  const title = "测试" + "🌈".repeat(198);
  const getTitle = async () => (await request("threads")).data.find(thread => thread.id === id(1)).name;
  assert.equal(await getTitle(), "Old");
  assert.deepEqual(await request(rename, { name: "  " + title + "  " }), { threadId: id(1), name: title });
  assert.equal(await getTitle(), title);
  await request(rename, { name: "Second" });
  assert.equal((await request("threads/" + id(1))).thread.name, "Second");
  assert.deepEqual(writes, [title, "Second"].map(name => ({ method: "thread/name/set", params: { threadId: id(1), name } })));
});

test("restoring a Cloudex-only archive is local, honors the selected scope and leaves queues paused", async t => {
  const rpc = t.mock.method(CodexClient.prototype, "request", async () => { throw new Error("Unexpected RPC"); });
  await Promise.all([create(2), create(3)]);
  await request(route(2, "archive"), { archiveScope: "codex" }, 409);
  await request(route(2, "archive"), { archiveScope: null }, 422);
  assert.equal((await request(route(2, "queue"))).paused, false);
  await Promise.all([request(route(2, "archive"), { archiveScope: "cloudex" }), request(route(3, "archive"), {})]);
  const list = await request("threads?archived=true");
  assert.equal(list.total, 2);
  assert.ok(list.data.every(thread => thread.archiveScope === "cloudex"));
  const restore = route(2, "unarchive");
  await request(restore, {}, 422);
  await request(restore, { archiveScope: "codex" }, 409);
  await request(restore, { archiveScope: "cloudex" }, 401, false);
  assert.deepEqual(await request(restore, { archiveScope: "cloudex" }), { threadId: id(2), archived: false });
  await request(restore, { archiveScope: "cloudex" }, 409);
  assert.equal((await request(route(2, "queue"))).paused, true);
  assert.deepEqual([...await readArchiveSet()], [id(3)]);
  assert.ok((await request("threads")).data.some(t => t.id === id(2)));
  assert.equal(rpc.mock.callCount(), 0);
});

test("native archive wins over a local marker and is cleared only after confirmed restoration", async t => {
  await create(4, {}, archived);
  await archiveCliThread(id(4));
  const writes = [];
  let fail = true;
  t.mock.method(CodexClient.prototype, "request", async (method, params) => {
    if (method === "thread/read") return { thread: row(4) };
    if (method === "thread/list") {
      assert.equal(params.archived, true);
      assert.equal(params.currentAccountOnly, true);
      assert.deepEqual(params.includedThreadIds, [id(4)]);
      return { data: [row(4)] };
    }
    writes.push([method, params]);
    if (fail) throw new CodexError("no reply");
    await fs.rename(file(4, archived), file(4));
    return { thread: row(4) };
  });
  const restore = route(4, "unarchive");
  const list = await request("threads?archived=true");
  assert.equal(list.data.find(t => t.id === id(4)).archiveScope, "codex");
  await request(restore, { archiveScope: "cloudex" }, 409);
  await request(restore, { archiveScope: "codex" }, 502);
  assert.ok((await readArchiveSet()).has(id(4)));
  fail = false;
  assert.deepEqual(await request(restore, { archiveScope: "codex" }), { archived: false, threadId: id(4) });
  assert.ok(!(await readArchiveSet()).has(id(4)));
  assert.ok((await request("threads")).data.some(t => t.id === id(4)));
  assert.deepEqual(writes, Array(2).fill(["thread/unarchive", { threadId: id(4) }]));
});

test("recovery and rename refuse children, internal tasks and Codex IDs on a Claude-only host", async t => {
  const rpc = t.mock.method(CodexClient.prototype, "request", async () => { throw new Error("Unexpected RPC"); });
  await create(8, {}, archived);
  await create(5, { parent_thread_id: id(8) }, archived);
  await create(6, { thread_source: "guardian_review" }, archived);
  const list = (await request("threads?archived=true")).data;
  assert.ok(!list.some(t => [id(5), id(6)].includes(t.id)));
  assert.equal(list.find(t => t.id === id(8)).subagents.find(t => t.id === id(5)).archiveScope, undefined);
  for (const n of [5, 6]) {
    await request(route(n, "rename"), { name: "denied" }, 403);
    await request(route(n, "unarchive"), { archiveScope: "codex" }, 409);
  }
  config.providers = ["claude"];
  const health = await request("health");
  assert.equal(health.threadRename, false);
  assert.equal(health.threadUnarchive, false);
  assert.equal(health.cliThreadUnarchive, true);
  await request(route(8, "rename"), { name: "no" }, 501);
  await request(route(8, "unarchive"), { archiveScope: "cloudex" }, 409);
  assert.equal(rpc.mock.callCount(), 0);
});

test("archive rechecks ongoing work and prompts in the tree before pausing the queue", async t => {
  await create(9);
  await create(10, { parent_thread_id: id(9) });
  const archive = route(9, "archive");
  const event = type => JSON.stringify({ type: "event_msg", timestamp: new Date().toISOString(),
    payload: { type, turn_id: "running" } }) + "\n";
  const rpc = t.mock.method(CodexClient.prototype, "request", async () => { throw new Error("Unexpected RPC"); });
  for (const n of [9, 10]) {
    await fs.appendFile(file(n), event("task_started"));
    await request(archive, {}, 409);
    await fs.appendFile(file(n), event("task_complete"));
  }
  let peer;
  t.mock.method(CodexClient.prototype, "listModels", async function() { peer = this; return { data: [] }; });
  await request("models");
  for (const method of ["item/commandExecution/requestApproval", "item/tool/requestUserInput"]) {
    peer.emit("serverRequest", { id: 21, method, params: { threadId: id(10), turnId: "turn", itemId: "step" } });
    await request(archive, {}, 409);
    peer.emit("notification", { method: "serverRequest/resolved", params: { requestId: 21, threadId: id(10) } });
  }
  assert.equal((await request(route(9, "queue"))).paused, false);
  assert.equal((await readArchiveSet()).has(id(9)), false);
  await request(archive, {});
  assert.equal((await request(route(9, "queue"))).paused, true);
  assert.equal(rpc.mock.callCount(), 0);
});

test("a detached thread/read result cannot authorize metadata changes outside the current account", async t => {
  config.historySource = "api-only";
  const writes = [];
  t.mock.method(CodexClient.prototype, "request", async method => {
    if (method === "thread/read") return { thread: row(14) };
    if (method === "thread/list") return { data: [] };
    writes.push(method);
    return {};
  });
  await request(route(14, "rename"), { name: "stale" }, 409);
  await request(route(14, "unarchive"), { archiveScope: "codex" }, 409);
  const error = await request(route(14, "archive"), { archiveScope: "codex" }, 409);
  assert.equal(error.queuePaused, undefined);
  assert.equal((await request(route(14, "queue"))).paused, false);
  assert.deepEqual(writes, []);
});

test("a failed or uncertain archive reports that dispatch remains paused and does not replay", async t => {
  config.historySource = "api-only";
  const writes = [];
  let confirmed = true;
  t.mock.method(CodexClient.prototype, "request", async method => {
    if (method === "thread/read") return { thread: row(21) };
    if (method === "thread/list") return { data: [row(21)] };
    writes.push(method);
    if (confirmed) throw new CodexError("Rejected", { error: { code: -32602 } });
    throw new CodexError("No response");
  });
  for (confirmed of [true, false]) {
    const error = await request(route(21, "archive"), { archiveScope: "codex" }, 502);
    assert.equal(error.queuePaused, true);
    assert.equal(error.sendUnconfirmed, !confirmed);
    assert.equal((await request(route(21, "queue"))).paused, true);
  }
  assert.deepEqual(writes, ["thread/archive", "thread/archive"]);
});

test("an old peer cannot trigger a second rename after explicit method rejection", async t => {
  await create(11);
  let peer;
  const writes = [];
  t.mock.method(CodexClient.prototype, "request", async function(method, params) {
    peer = this;
    if (method === "thread/read") return { thread: row(11) };
    if (method === "thread/list") return { data: [row(11)] };
    writes.push([method, params]);
    throw new CodexError("Method not found", { error: { code: -32601 } });
  });
  await request(route(11, "rename"), { name: "Test" }, 501);
  assert.equal((await request("health")).threadRename, false);
  await request(route(11, "rename"), { name: "Other" }, 501);
  assert.equal(writes.length, 1);
  peer.emit("disconnected");
  assert.equal((await request("health")).threadRename, true);
});

test("mismatched, hidden and switched-account peers cannot authorize a rename", async t => {
  await create(12);
  const writes = [];
  let target;
  t.mock.method(CodexClient.prototype, "request", async function(method) {
    if (method === "thread/read") {
      if (!target) this.emit("notification", { method: "account/updated", params: {} });
      return { thread: target || row(12) };
    }
    writes.push(method);
    return {};
  });
  for (const [thread, status] of [
    [row(13), 409], [row(12, { canAcceptDirectInput: false }), 403],
    [row(12, { attachedToThreadId: id(13) }), 403], [row(12, { cwd: os.tmpdir() }), 403], [null, 409],
  ]) {
    target = thread;
    await request(route(12, "rename"), { name: "stale" }, status);
  }
  assert.deepEqual(writes, []);
});

test("API-only restore verifies the archived root before writing and never leaks a thread body", async t => {
  config.historySource = "api-only";
  let present = true;
  const writes = [];
  t.mock.method(CodexClient.prototype, "request", async (method, params) => {
    if (method === "thread/list") return { data: params.archived === present ? [row(7)] : [] };
    if (method === "thread/read") return { thread: row(7) };
    writes.push([method, params]);
    present = false;
    return { thread: row(7, { turns: [{ private: true }] }) };
  });
  const list = await request("threads?archived=true");
  assert.equal(list.data[0].archiveScope, "codex");
  await request(route(7, "unarchive"), { archiveScope: "cloudex" }, 409);
  assert.deepEqual(await request(route(7, "unarchive"), { archiveScope: "codex" }), { threadId: id(7), archived: false });
  assert.deepEqual(writes, [["thread/unarchive", { threadId: id(7) }]]);
  await request(route(7, "unarchive"), { archiveScope: "codex" }, 409);
  assert.ok((await request("threads")).data.some(t => t.id === id(7)));
});

test("an older GET cannot authorize stale restoration or seed replay after an archive", async t => {
  config.historySource = "api-only";
  const target = row(15);
  let present = true;
  let lag;
  let started;
  const waiting = new Promise(resolve => { started = resolve; });
  const writes = [];
  t.mock.method(CodexClient.prototype, "request", async (method, params) => {
    if (method === "thread/list") {
      const old = params.archived === present && !params.sourceKinds.every(kind => kind.startsWith("subAgent"));
      if (old && !lag) {
        started();
        await new Promise(resolve => { lag = resolve; });
      }
      return { data: old ? [target] : [] };
    }
    if (method === "thread/read") return { thread: target };
    writes.push(method);
    return { thread: target };
  });
  const earlier = request("threads?archived=true");
  await waiting;
  present = false;
  const restoring = request(route(15, "unarchive"), { archiveScope: "codex" }, 409);
  await new Promise(resolve => setImmediate(resolve));
  lag();
  await Promise.all([earlier, restoring]);
  assert.deepEqual(writes, []);

  const open = async () => {
    const stream = new EventEmitter();
    stream.body = "";
    stream.writeHead = () => {};
    stream.write = value => { stream.body += value; };
    await handle({ method: "GET", headers: { authorization: "Bearer actions-only" } }, stream,
      new URL("http://localhost/api/events?view=mobile"));
    t.after(() => stream.emit("close"));
    return stream;
  };
  const first = await open();
  for (let i = 0; i < 100 && !first.body.includes(target.id); i++) await new Promise(resolve => setTimeout(resolve, 10));
  assert.ok(first.body.includes(target.id));
  await request(route(15, "archive"), { archiveScope: "cloudex" }, 409);
  await request(route(15, "archive"), { archiveScope: "codex" });
  present = true;
  const second = await open();
  assert.ok(!second.body.includes(target.id));
});

test("Windows without a control socket can restore only a local archive and never launches Codex", async t => {
  const platform = Object.getOwnPropertyDescriptor(process, "platform");
  let peer;
  t.mock.method(CodexClient.prototype, "listModels", async function() { peer = this; return { data: [] }; });
  await request("models");
  const socket = peer.socket;
  t.after(() => {
    Object.defineProperty(process, "platform", platform);
    peer.socket = socket;
  });
  Object.defineProperty(process, "platform", { value: "win32" });
  peer.socket = null;
  const rpc = t.mock.method(CodexClient.prototype, "request", async () => { throw new Error("Unexpected RPC"); });
  const health = await request("health");
  assert.equal(health.threadGoal, false);
  assert.equal(health.threadRename, false);
  assert.equal(health.threadUnarchive, true);
  await create(19, {}, archived);
  await create(20);
  await archiveCliThread(id(20));
  const listed = (await request("threads?archived=true")).data;
  assert.equal(listed.find(t => t.id === id(19)).archiveScope, undefined);
  assert.equal(listed.find(t => t.id === id(20)).archiveScope, "cloudex");
  await request(route(19, "unarchive"), { archiveScope: "codex" }, 409);
  await request(route(20, "unarchive"), { archiveScope: "cloudex" });
  await request(route(20, "rename"), { name: "no" }, 501);
  await request(route(20, "goal"), null, 501);
  assert.equal(rpc.mock.callCount(), 0);
});
