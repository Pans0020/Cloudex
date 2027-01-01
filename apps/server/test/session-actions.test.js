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

const sampleState = (revision, firstUnread = null) => ({ revision, firstUnread });
const unreadStart = sampleState("r1", { type: "threadStart" });
const seen = sampleState("r2");
const setSeen = { operation: "read", expectedRevision: "r1" };

// The controller must not open a control channel for an optional directory badge.
async function connectedPeer(t, roots = [], parents = {}) {
  let peer;
  t.mock.method(CodexClient.prototype, "listModels", async function() {
    peer = this;
    this.socket = { closed: false };
    return { data: [] };
  });
  await request("models");
  const ids = [...roots, ...Object.keys(parents)];
  t.after(async () => {
    peer.socket = null;
    peer.emit("disconnected");
    // Other session-action cases share this temporary Codex home.
    const archived = await readArchiveSet();
    for (const n of ids) {
      if (archived.has(id(n))) await archiveCliThread(id(n), false);
      await fs.rm(file(n), { force: true });
    }
  });
  await Promise.all(ids.map(n => create(n, parents[n] ? { parent_thread_id: id(parents[n]) } : {})));
  return peer;
}

test("read states use only indexed, current-account, visible roots without reading a turn", async t => {
  const peer = await connectedPeer(t, [200, 201, 202, 203, 204, 205, 206, 217, 218, 219], { 207: 200 });
  await archiveCliThread(id(206), true);
  const earliest = sampleState("r3", { type: "turn", turnId: "turn-1" });
  const calls = [];
  t.mock.method(CodexClient.prototype, "request", async (method, params) => {
    calls.push(method);
    assert.equal(method, "thread/list");
    assert.ok(params.currentAccountOnly && params.useStateDbOnly && !params.archived);
    assert.ok(params.sourceKinds.includes("vscode"));
    assert.ok(params.includedThreadIds.includes(id(200)));
    assert.ok(!params.includedThreadIds.includes(id(206)) && !params.includedThreadIds.includes(id(207)));
    if (params.cursor === "next") {
      return { data: [row(205)], readStates: { [id(205)]: earliest } };
    }
    // The peer must not be able to smuggle an extra ID or unread metadata.
    return { data: [row(200), row(201), row(202, { parentThreadId: id(200) }), row(203), row(204), row(206), row(207),
      row(217, { canAcceptDirectInput: false }), row(218, { attachedToThreadId: id(200) }), row(219, { cwd: home })],
      readStates: { [id(200)]: { ...unreadStart, private: "omitted" }, [id(201)]: seen, [id(202)]: seen,
        [id(203)]: sampleState("x", { type: "turn" }), [id(204)]: { revision: "" }, [id(206)]: seen, [id(207)]: seen,
        [id(217)]: seen, [id(218)]: seen, [id(219)]: seen, [id(421)]: unreadStart }, nextCursor: "next" };
  });
  await request("read-states", null, 401, false);
  assert.equal((await request("health")).threadReadState, true);
  assert.deepEqual(await request("read-states"), { data: { [id(200)]: unreadStart, [id(201)]: seen, [id(205)]: earliest } });
  assert.deepEqual(calls, ["thread/list", "thread/list"]);
  peer.connecting = Promise.resolve();
  try {
    assert.equal((await request("health")).threadReadState, false);
    await request(route(200, "read-state"), setSeen, 503);
  } finally { peer.connecting = null; }
  peer.socket.closed = true;
  assert.equal((await request("health")).threadReadState, false);
  await request("read-states", null, 503);
  await request(route(200, "read-state"), setSeen, 503);
  assert.equal(calls.length, 2);
});

test("read state consumers share only a current in-flight batch, never one predating a notification", { timeout: 4000 }, async t => {
  const peer = await connectedPeer(t, [230]);
  const started = Promise.withResolvers();
  const pause = Promise.withResolvers();
  let first = true;
  const rpc = t.mock.method(CodexClient.prototype, "request", async method => {
    assert.equal(method, "thread/list");
    const initial = first;
    if (initial) { first = false; started.resolve(); await pause.promise; }
    return { data: [row(230)], readStates: { [id(230)]: initial ? unreadStart : seen } };
  });
  const a = request("read-states"), b = request("read-states");
  await started.promise;
  try {
    assert.equal(rpc.mock.callCount(), 1);
    peer.emit("notification", { method: "thread/readState/changed", params: { threadId: id(230), readState: seen } });
    assert.deepEqual((await request("read-states")).data[id(230)], seen);
  } finally { pause.resolve(); }
  assert.deepEqual(await a, await b);
  assert.equal(rpc.mock.callCount(), 2);
  assert.deepEqual((await request("read-states")).data[id(230)], seen);
  assert.equal(rpc.mock.callCount(), 3);
});

test("read states split 101 roots into bounded batches and rebuild the API directory after reconnect", async t => {
  const peer = await connectedPeer(t);
  config.historySource = "api-only";
  let roots = Array.from({ length: 101 }, (_, i) => row(300 + i));
  const batches = [];
  t.mock.method(CodexClient.prototype, "request", async (method, params) => {
    assert.equal(method, "thread/list");
    assert.equal(params.currentAccountOnly, true);
    const ids = params.includedThreadIds;
    if (!ids) {
      if (params.archived) return { data: [] };
      return params.cursor ? { data: roots.slice(100) }
        : { data: roots.slice(0, 100), nextCursor: roots.length > 100 ? "more" : null };
    }
    assert.ok(ids.length > 0 && ids.length <= 100);
    assert.ok(params.useStateDbOnly && !params.archived);
    batches.push(ids);
    const data = roots.filter(thread => ids.includes(thread.id)).reverse();
    return { data, readStates: Object.fromEntries(data.map(thread => [thread.id, sampleState(thread.id)])) };
  });
  await request("threads");
  const expected = () => Object.fromEntries(roots.map(thread => [thread.id, sampleState(thread.id)]));
  assert.deepEqual((await request("read-states")).data, expected());
  assert.deepEqual(batches.map(ids => ids.length), [100, 1]);
  assert.deepEqual(batches.flat().sort(), Object.keys(expected()).sort());

  peer.socket = null;
  peer.emit("disconnected");
  roots = [row(401)];
  peer.socket = { closed: false };
  assert.deepEqual((await request("read-states")).data, expected());
  assert.deepEqual(batches.at(-1), [id(401)]);
});

test("read states stop paging when older peers ignore ID filters or omit readStates", async t => {
  await connectedPeer(t, [212, 220]);
  let omitStates = false;
  const rpc = t.mock.method(CodexClient.prototype, "request", async (method, params) => {
    assert.equal(method, "thread/list");
    assert.ok(!params.cursor);
    assert.ok(params.includedThreadIds.includes(id(212)));
    return omitStates ? { data: [row(212)], nextCursor: "more" }
      : { data: [row(999)], readStates: { [id(999)]: seen, [id(212)]: seen }, nextCursor: "more" };
  });
  assert.deepEqual(await request("read-states"), { data: {} });
  await request(route(212, "read-state"), setSeen, 409);
  omitStates = true;
  assert.deepEqual(await request("read-states"), { data: {} });
  assert.equal(rpc.mock.callCount(), 3);
});

test("a late archive notification restarts one read, dropping every stale marker", async t => {
  await connectedPeer(t, [231, 232]);
  const calls = [];
  t.mock.method(CodexClient.prototype, "request", async (method, params) => {
    assert.equal(method, "thread/list");
    calls.push([...params.includedThreadIds].sort());
    if (calls.length === 1) await archiveCliThread(id(231));
    if (calls.length !== 2) notifyHistoryChanged(path.join(home, "state", "archived-cli-threads.json"));
    return { data: [row(231), row(232)], readStates: { [id(231)]: unreadStart, [id(232)]: calls.length === 2 ? seen : unreadStart } };
  });
  assert.deepEqual((await request("read-states")).data, { [id(232)]: seen });
  assert.deepEqual(calls, [[id(231), id(232)], [id(232)]]);
  // If the directory remains unstable, fail closed instead of retrying indefinitely.
  assert.equal((await request("read-states", null, 409)).data, undefined);
  assert.equal(calls.length, 4);
});

test("read states discard earlier pages if the account changes or the control socket closes", async t => {
  const peer = await connectedPeer(t, [213, 214]);
  let disconnect = false;
  const rpc = t.mock.method(CodexClient.prototype, "request", async (method, params) => {
    assert.equal(method, "thread/list");
    if (!params.cursor) return { data: [row(213)], readStates: { [id(213)]: unreadStart }, nextCursor: "more" };
    assert.equal(params.cursor, "more");
    if (disconnect) {
      peer.socket = null;
      peer.emit("disconnected");
    } else peer.emit("notification", { method: "account/updated", params: {} });
    return { data: [row(214)], readStates: { [id(214)]: seen } };
  });
  assert.equal((await request("read-states", null, 409)).data, undefined);
  disconnect = true;
  assert.equal((await request("read-states", null, 409)).data, undefined);
  assert.equal(rpc.mock.callCount(), 4);
});

test("read state edits require a seen revision, a live main thread and exactly one explicit write", async t => {
  const peer = await connectedPeer(t, [209, 211], { 210: 209 });
  await archiveCliThread(id(211), true);
  const action = route(209, "read-state");
  const writes = [];
  const unreadAgain = sampleState("r3", { type: "threadStart" });
  let current = unreadStart;
  let conflict = false;
  let switched = false;
  let revoked = false;
  let unsupported = false;
  t.mock.method(CodexClient.prototype, "request", async (method, params) => {
    if (method === "thread/list") {
      assert.deepEqual(params.includedThreadIds, [id(209)]);
      assert.ok(params.currentAccountOnly && !params.archived);
      if (switched) peer.emit("notification", { method: "account/updated", params: {} });
      return { data: revoked ? [] : [row(209)], readStates: { [id(209)]: current } };
    }
    assert.equal(method, "thread/readState/update");
    writes.push(params);
    if (unsupported) throw new CodexError("Unknown method", { error: { code: -32601 } });
    if (conflict) throw new CodexError("read state changed", { error: { code: -32600,
      data: { reason: "readStateConflict", readState: sampleState("r4") } } });
    current = params.operation.type === "read" ? seen : unreadAgain;
    return { readState: { ...current, secret: "not projected" } };
  });
  for (const bad of [{}, { ...setSeen, expectedRevision: "" }, { ...setSeen, expectedRevision: 9 },
    { ...setSeen, expectedRevision: "a".repeat(2049) },
    { ...setSeen, operation: { type: "read" } }, { ...setSeen, operation: "all" }]) await request(action, bad, 422);
  await request(action, setSeen, 401, false);
  await request(route(210, "read-state"), setSeen, 403);
  await request(route(211, "read-state"), setSeen, 403);
  await request(action, { ...setSeen, expectedRevision: "old" }, 409);
  revoked = true;
  await request(action, setSeen, 409);
  revoked = false;
  switched = true;
  await request(action, setSeen, 409);
  switched = false;
  assert.equal(writes.length, 0);
  assert.deepEqual(await request(action, setSeen), { threadId: id(209), readState: seen });
  assert.deepEqual(writes, [{ threadId: id(209), expectedRevision: "r1", operation: { type: "read" } }]);
  await request(action, setSeen, 409);
  const unread = { expectedRevision: "r2", operation: "unread" };
  conflict = true;
  await request(action, unread, 409);
  assert.equal(writes.length, 2);
  assert.deepEqual(writes[1], { threadId: id(209), expectedRevision: "r2", operation: { type: "unread" } });
  conflict = false;
  assert.deepEqual(await request(action, unread), { threadId: id(209), readState: unreadAgain });
  assert.deepEqual(writes[2], writes[1]);
  await request(action, unread, 409);
  const markAgain = { ...setSeen, expectedRevision: unreadAgain.revision };
  unsupported = true;
  await request(action, markAgain, 501);
  await request(action, markAgain, 501);
  assert.equal((await request("health")).threadReadState, false);
  assert.equal(writes.length, 4);
});

test("read state updates stop on archive, discard stale acknowledgments and never repeat a lost write", async t => {
  const peer = await connectedPeer(t, [215, 216, 221]);
  const calls = [];
  t.mock.method(CodexClient.prototype, "request", async (method, params) => {
    calls.push(method);
    if (method === "thread/list") {
      const [threadId] = params.includedThreadIds;
      assert.equal(params.includedThreadIds.length, 1);
      if (threadId === id(215)) {
        await archiveCliThread(threadId);
        notifyHistoryChanged(path.join(home, "state", "archived-cli-threads.json"));
      }
      return { data: [{ id: threadId, cwd: "/example" }], readStates: { [threadId]: unreadStart } };
    }
    if (params.threadId === id(221)) {
      peer.emit("notification", { method: "account/updated", params: {} });
      return { readState: seen };
    }
    assert.equal(params.threadId, id(216));
    peer.socket = null;
    peer.emit("disconnected");
    throw new CodexError("Connection lost after dispatch");
  });
  await request(route(215, "read-state"), setSeen, 409);
  await request(route(215, "read-state"), setSeen, 403);
  assert.equal((await request(route(221, "read-state"), setSeen, 409)).readState, undefined);
  await request(route(216, "read-state"), setSeen, 409);
  await request(route(216, "read-state"), setSeen, 503);
  assert.deepEqual(calls, ["thread/list", "thread/list", "thread/readState/update", "thread/list", "thread/readState/update"]);
});

test("global read-state signals invalidate every view without exposing unrelated thread identities", async t => {
  const peer = await connectedPeer(t);
  const notify = readState => peer.emit("notification", { method: "thread/readState/changed",
    params: { threadId: id(991), readState, private: "sensitive" } });
  for (const query of ["?view=mobile", ""]) {
    const stream = new EventEmitter();
    stream.writeHead = () => {};
    let events = "";
    stream.write = value => { events += value; };
    try {
      await handle({ method: "GET", headers: { authorization: "Bearer actions-only" } }, stream,
        new URL("http://localhost/api/events" + query));
      events = "";
      notify({ revision: "invalid", firstUnread: { type: "secret" } });
      assert.equal(events, "");
      notify(sampleState("private", { type: "turn", turnId: "private-turn" }));
      assert.equal(events, "event: readStates/changed\ndata: {}\n\n");
      events = "";
      peer.emit("disconnected");
      assert.equal(events, 'event: readStates/changed\ndata: {"reset":true}\n\n');
    } finally { stream.emit("close"); }
  }
});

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

test("API-only detail and writes ignore a local parent even before the first project list", async t => {
  config.historySource = "api-only";
  await create(904);
  await create(905, { parent_thread_id: id(904), agent_nickname: "old-local-agent" });
  const writes = [];
  let peer;
  t.mock.method(CodexClient.prototype, "request", async function (method, params) {
    peer = this;
    if (method === "thread/read") return { thread: row(params.threadId === id(904) ? 904 : 905, { turns: [] }) };
    if (method === "thread/list") return { data: [row(905)] };
    writes.push(method);
    return {};
  });
  t.after(async () => {
    peer?.emit("disconnected");
    await Promise.all([904, 905].map(n => fs.unlink(file(n))));
  });
  const parent = await request("threads/" + id(904) + "?view=compact");
  assert.deepEqual(parent.thread.subagents, []);
  const target = await request("threads/" + id(905));
  assert.equal(target.thread.parentThreadId, null);
  assert.notEqual(target.thread.canAcceptDirectInput, false);
  await request(route(905, "rename"), { name: "Remote" });
  assert.deepEqual(writes, ["thread/name/set"]);
});

test("API-only lists discover current-account descendants and never splice in local rollouts", async t => {
  config.historySource = "api-only";
  await create(906, { agent_nickname: "old-local-root" });
  await create(907, { parent_thread_id: id(906), agent_nickname: "old-local-child" });
  const remote = row(906, { historyMode: "paginated" });
  const probes = [];
  let peer;
  t.mock.method(CodexClient.prototype, "request", async function (method, params) {
    peer = this;
    if (method === "thread/read") return { thread: { ...remote, turns: [] } };
    if (method === "thread/turns/list") return { data: params.threadId === id(908) ? [{ id: "t", status: "completed" }] : [] };
    assert.equal(method, "thread/list");
    assert.equal(params.currentAccountOnly, true);
    if (params.ancestorThreadId) {
      probes.push(params.ancestorThreadId);
      return { data: params.archived ? [row(908, { parentThreadId: id(906), agentNickname: "remote" })] : [] };
    }
    return { data: params.archived ? [] : [remote] };
  });
  t.after(async () => {
    peer?.emit("disconnected");
    await Promise.all([906, 907].map(n => fs.unlink(file(n))));
  });
  const directory = await request("projects");
  assert.equal(directory.total, 1);
  assert.doesNotMatch(JSON.stringify(directory), /old-local/);
  for (const thread of [directory.data[0].threads[0], (await request("threads/" + id(906))).thread]) {
    assert.deepEqual(thread.subagents.map(child => [child.id, child.agentStatus]), [[id(908), "completed"]]);
    assert.equal(thread.subagents[0].canAcceptDirectInput, false);
  }
  await request("projects");
  assert.deepEqual(probes, [id(906), id(906)], "unchanged roots reuse both archive queries");
  peer.emit("notification", { method: "account/updated", params: {} });
  assert.deepEqual((await request("threads/" + id(906))).thread.subagents, []);
  await request("projects");
  assert.equal(probes.length, 4);
});

test("a stale detail cannot replace a new provider with an ambiguous mapping", async t => {
  const { QwenProvider } = await import("../src/qwen-provider.js");
  config.historySource = "api-only";
  config.providers = ["codex", "qwen"];
  const target = row(909);
  const owner = { ...target, provider: "qwen", preview: "current" };
  t.mock.method(QwenProvider.prototype, "hasThread", async () => false);
  t.mock.method(QwenProvider.prototype, "listThreads", async () => [owner]);
  t.mock.method(QwenProvider.prototype, "readThread", async () => ({ thread: owner, turns: [] }));
  const pending = Promise.withResolvers(), started = Promise.withResolvers();
  t.mock.method(CodexClient.prototype, "request", async function(method) {
    if (method === "thread/list") return { data: [] };
    assert.equal(method, "thread/read");
    started.resolve(this);
    return pending.promise;
  });
  const route = "threads/" + target.id;
  const stale = request(route, undefined, 409);
  const peer = await started.promise;
  t.after(() => peer.emit("disconnected"));
  peer.emit("notification", { method: "account/updated", params: {} });
  assert.equal((await request("projects")).data[0].threads[0].provider, "qwen");
  pending.resolve({ thread: { ...target, turns: [] } });
  await stale;
  assert.equal((await request(route)).thread.preview, "current");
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

test("a stale phone cannot resume a local queue while its rollout is archived", async t => {
  const rpc = t.mock.method(CodexClient.prototype, "request", async () => { throw new Error("No resume or write"); });
  await create(240);
  await create(241, {}, archived);
  const queue = route(240, "queue");
  await request(queue, { action: "pause" });
  await request(queue, { id: "archived-note", message: "still here" }, 202);
  await request(route(240, "archive"), { archiveScope: "cloudex" });
  const before = await request(queue);
  await request(queue, { action: "resume" }, 409);
  await request(route(241, "queue"), { action: "resume" }, 409);
  assert.deepEqual(await request(queue), before);
  assert.equal(before.items[0].body.message, "still here");
  assert.equal(before.paused, true);
  assert.equal(rpc.mock.callCount(), 0);
});

test("a remote archive blocks resume during the write and after it succeeds", { timeout: 4000 }, async t => {
  config.historySource = "api-only";
  const item = row(242, { status: { type: "idle" } });
  const writes = [], archiving = Promise.withResolvers(), finish = Promise.withResolvers();
  let hidden = false;
  t.mock.method(CodexClient.prototype, "request", async (method, params) => {
    if (method === "thread/read") return { thread: item };
    if (method === "thread/list") return { data: params.archived === hidden ? [item] : [] };
    writes.push(method);
    if (method === "thread/archive") {
      archiving.resolve();
      await finish.promise;
      hidden = true;
    }
    return {};
  });
  const queue = route(242, "queue");
  const archive = request(route(242, "archive"), { archiveScope: "codex" });
  await archiving.promise;
  try {
    await request(queue, { action: "resume" }, 409);
  } finally { finish.resolve(); await archive; }
  await request(queue, { action: "resume" }, 409);
  assert.deepEqual(writes, ["thread/archive"]);
  assert.equal((await request(queue)).paused, true);
});

test("an external archive pauses the queue, even if an earlier task finishes afterwards", async t => {
  config.historySource = "api-only";
  const peer = await connectedPeer(t);
  const item = row(243, { status: { type: "active" }, turns: [] });
  const writes = [];
  t.mock.method(CodexClient.prototype, "request", async (method, params) => {
    if (method === "thread/read") return { thread: item };
    if (method === "thread/list") return { data: [] };
    writes.push(method);
    return {};
  });
  const queue = route(243, "queue");
  await request(queue, { id: "archived-body", message: "retain" }, 202);
  peer.emit("notification", { method: "thread/archived", params: { threadId: item.id } });
  item.status = { type: "idle" };
  peer.emit("notification", { method: "turn/completed", params: { threadId: item.id, turn: { id: "other", status: "completed" } } });
  const paused = await request(queue);
  assert.equal(paused.paused, true);
  assert.equal(paused.items[0].status, "pending");
  await request(queue, { action: "resume" }, 409);
  assert.deepEqual(writes, []);
});

test("a claimed queue checks membership even if the remote archive notification was missed", async t => {
  config.historySource = "api-only";
  const item = row(244, { status: { type: "idle" }, turns: [] });
  t.mock.method(CodexClient.prototype, "ensureConnected", async () => {});
  const writes = [];
  t.mock.method(CodexClient.prototype, "request", async (method, params) => {
    if (method === "thread/read") return { thread: item };
    if (method === "thread/list") return { data: [] };
    writes.push(method);
    return {};
  });
  const queue = route(244, "queue");
  await request(queue, { id: "unlisted-body", message: "retain" }, 202);
  let result;
  for (let i = 0; i < 100; i++) {
    result = await request(queue);
    if (result.paused || writes.length) break;
    await new Promise(resolve => setTimeout(resolve, 5));
  }
  assert.deepEqual(writes, []);
  assert.equal(result.paused, true);
  assert.equal(result.items[0].body.message, "retain");
  assert.equal(result.items[0].status, "blocked");
});

test("a lost completion across account updates releases only the matching turn after a live idle read", async t => {
  config.historySource = "api-only";
  const peer = await connectedPeer(t);
  const item = row(245, { status: { type: "idle" }, turns: [] });
  const turns = [];
  t.mock.method(CodexClient.prototype, "ensureConnected", async () => {});
  t.mock.method(CodexClient.prototype, "request", async (method, params) => {
    if (method === "thread/read" || method === "thread/resume") return { thread: structuredClone(item) };
    if (method === "turn/start") {
      const turn = { id: "owned-" + turns.length, status: "inProgress" };
      turns.push(turn);
      peer.onMessage(JSON.stringify({ method: "turn/started", params: { threadId: item.id, turn } }));
      return { turn };
    }
    if (method === "thread/list") return { data: [item] };
    assert.equal(method, "thread/unsubscribe");
    return {};
  });
  const send = route(245, "message");
  await request(send, { message: "first" }, 202);
  const reset = () => peer.emit("notification", { method: "account/updated", params: {} });
  reset(); reset();
  item.status = { type: "active" };
  await request("threads/" + item.id);
  await request(send, { message: "still running" }, 409);
  item.status = { type: "idle" };
  await request("threads/" + item.id);
  assert.equal(peer.getActiveTurn(item.id), undefined);
  await request(send, { message: "second" }, 202);
  reset();
  peer.setActiveTurn(item.id, "external");
  await request("threads/" + item.id);
  assert.equal(peer.getActiveTurn(item.id), "external");
  await request(send, { message: "replacement must survive" }, 409);
  assert.equal(turns.length, 2);
  peer.onMessage(JSON.stringify({ method: "thread/closed", params: { threadId: item.id } }));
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
