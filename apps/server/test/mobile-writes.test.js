import test, { after } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { EventEmitter } from "node:events";
import { Readable } from "node:stream";

// Real HTTP handlers and queue journal, with no listening socket or Codex process.
const root = await fs.mkdtemp(path.join(os.tmpdir(), "cloudex-mobile-writes-"));
after(() => fs.rm(root, { recursive: true, force: true }));
Object.assign(process.env, {
  AUTH_TOKEN: "writes-only", CLOUDEX_AGENT_PROVIDER: "codex", CLOUDEX_HISTORY_SOURCE: "api-only",
  CODEX_HOME: root, CODEX_BIN: path.join(root, "no-codex"), CODEX_SESSIONS_DIR: path.join(root, "sessions"),
  CODEX_CONFIG_PATH: path.join(root, "config.toml"), CODEX_CONTROL_SOCKET: path.join(root, "no-socket"),
  CLOUDEX_STATE_DIR: root, FILE_ROOTS: root, DEFAULT_CWD: root,
});
const { CodexClient, CodexError } = await import("../src/codex-client.js");
const threads = new Map();
const calls = [];
let peer;
let turnNumber = 0;
function seed(id, extra = {}) {
  const thread = { id, cwd: root, status: { type: "idle" }, turns: [], ...extra };
  threads.set(id, thread);
  return thread;
}
function notify(threadId, method, turn) {
  peer.onMessage(JSON.stringify({ method, params: { threadId, turn } }));
}
const rpc = {
  "thread/list": () => ({ data: [] }),
  "thread/start": params => ({ thread: seed(`created-${threads.size}`, { historyMode: params.historyMode }) }),
  "thread/fork": () => ({ thread: seed(`forked-${threads.size}`) }),
  "thread/read": ({ threadId, includeTurns }) => {
    const { turns, ...thread } = threads.get(threadId);
    return { thread: includeTurns ? { ...thread, turns } : thread };
  },
  "thread/turns/list": ({ threadId }) => ({ data: threads.get(threadId).turns.toReversed() }),
  "thread/items/list": () => ({ data: [] }),
  "thread/resume": ({ threadId }) => ({ thread: threads.get(threadId) }),
  "thread/unsubscribe": () => ({}),
  // Leave history unchanged to simulate an accepted turn whose snapshot is lagging.
  "turn/start": () => ({ turn: { id: `turn-${++turnNumber}`, status: "inProgress" } }),
  "turn/steer": params => ({ turnId: params.expectedTurnId }),
  "turn/interrupt": () => ({}),
};
CodexClient.prototype.ensureConnected = async () => {};
CodexClient.prototype.connectWithRetry = async () => { throw new Error("Real connections are forbidden"); };
CodexClient.prototype.request = async function(method, params = {}) {
  peer = this;
  calls.push({ method, params: structuredClone(params) });
  assert.ok(Object.hasOwn(rpc, method), `unexpected RPC ${method}`);
  return structuredClone(await rpc[method](params));
};
const { handle, errorResponse } = await import("../src/server.js");

async function request(route, body, expected = 200, scope) {
  const req = body instanceof Readable ? body : Readable.from(body === undefined ? [] : [JSON.stringify(body)]);
  req.method = body === undefined ? "GET" : "POST";
  req.headers = { authorization: "Bearer writes-only", "content-type": "application/json" };
  if (scope) req.headers["x-cloudex-directory-scope"] = scope;
  const res = {
    writeHead(status) { this.status = status; },
    end(payload) { this.data = JSON.parse(payload); },
  };
  await handle(req, res, new URL(route, "http://localhost")).catch(error => errorResponse(res, error));
  assert.equal(res.status, expected, `${req.method} ${route}: ${JSON.stringify(res.data)}`);
  return res.data;
}
const paramsFor = (method, id) => calls.filter(call => call.method === method
  && (!id || call.params.threadId === id)).map(call => call.params);

test("child writes are forbidden before any RPC mutation or queue change", async () => {
  for (const child of [
    seed("child", { parentThreadId: "parent" }),
    seed("spawn", { source: { subAgent: { thread_spawn: { parent_thread_id: "parent" } } } }),
    seed("read-only", { canAcceptDirectInput: false }),
  ]) {
    const route = `/api/threads/${child.id}`;
    const before = await request(`${route}/queue`);
    const count = calls.length;
    for (const [action, data] of [
      ["message", { message: "write" }], ["queue", { message: "later", id: "child-queued-1" }],
      ["queue", { action: "pause" }], ["queue", { action: "cancel", id: "child-queued-1" }],
      ["steer", { message: "change" }], ["archive", {}], ["stop", {}], ["fork", { turnId: "source" }],
    ]) await request(`${route}/${action}`, data, 403);
    assert.deepEqual(await request(`${route}/queue`), before);
    assert.deepEqual(calls.slice(count).filter(c => !["thread/read", "thread/list"].includes(c.method)), []);
  }
});

test("malformed prompts, missing attachments and invalid turn options cannot create empty threads", async () => {
  const count = calls.length;
  for (const body of [
    { prompt: "" }, { prompt: " \n\t " }, { prompt: { text: "bad" } }, { files: [] },
    { prompt: "missing", files: [{ path: path.join(root, "gone.png") }] }, { files: [{ path: root }] },
    { prompt: "invalid", clientUserMessageId: " " }, { prompt: "invalid", serviceTierForTurn: 3 },
  ]) await request("/api/threads", body, 422);
  assert.deepEqual(calls.slice(count).filter(c => ["thread/start", "turn/start"].includes(c.method)), []);
});

test("image-only creation requests paginated history and keeps mobile overrides scoped to each turn", async () => {
  const image = path.join(root, "input.png");
  await fs.writeFile(image, "fixture");
  const options = { model: "gpt-6.3-astra", effort: "persistent", serviceTierForTurn: "priority", clientUserMessageId: "mobile-1" };
  const created = await request("/api/threads", { files: [{ path: image }], ...options }, 201);
  const id = created.thread.id;
  const start = paramsFor("thread/start").at(-1);
  assert.equal(start.historyMode, "paginated");
  assert.equal(start.model, options.model);
  for (const key of ["serviceTier", "serviceTierForTurn", "clientUserMessageId"]) assert.ok(!(key in start));
  const [first] = paramsFor("turn/start", id);
  assert.deepEqual(first.input, [{ type: "localImage", path: image }]);
  for (const [key, value] of Object.entries(options)) assert.equal(first[key], value);
  assert.ok(!("serviceTier" in first));
  notify(id, "turn/completed", { ...created.turn, status: "completed" });
  const next = { message: "  keep indent\n", serviceTierForTurn: "default", clientUserMessageId: "mobile-2" };
  const second = await request(`/api/threads/${id}/message`, next, 202);
  const continued = paramsFor("turn/start", id).at(-1);
  assert.deepEqual(continued.input, [{ type: "text", text: next.message }]);
  assert.equal(continued.serviceTierForTurn, "default");
  assert.equal(continued.clientUserMessageId, next.clientUserMessageId);
  notify(id, "turn/completed", { ...second.turn, status: "completed" });
  const legacy = await request(`/api/threads/${id}/message`, { message: "legacy" }, 202);
  const last = paramsFor("turn/start", id).at(-1);
  assert.ok(!("serviceTierForTurn" in last) && last.clientUserMessageId == null);
  assert.equal(paramsFor("turn/start", id).length, 3);
  notify(id, "turn/completed", { ...legacy.turn, status: "completed" });
});

test("stale turn IDs cannot redirect steering or pause a replacement turn's queue", async () => {
  const thread = seed("switch", { historyMode: "paginated", status: { type: "active" },
    turns: [{ id: "first", status: "inProgress" }] });
  const route = `/api/threads/${thread.id}`;
  const steer = { message: "guide", expectedTurnId: "first", clientUserMessageId: "mobile-steer", serviceTierForTurn: "priority" };
  await request(`${route}/steer`, steer, 202);
  assert.deepEqual(paramsFor("turn/steer", thread.id), [{ threadId: thread.id, expectedTurnId: "first",
    clientUserMessageId: "mobile-steer", input: [{ type: "text", text: steer.message }] }]);
  thread.turns[0].status = "completed";
  thread.turns.push({ id: "replacement", status: "inProgress" });
  const before = await request(`${route}/queue`);
  await request(`${route}/steer`, steer, 409);
  await request(`${route}/stop`, { expectedTurnId: "first" }, 409);
  assert.deepEqual(await request(`${route}/queue`), before);
  assert.equal(paramsFor("turn/steer", thread.id).length, 1);
  assert.equal(paramsFor("turn/interrupt", thread.id).length, 0);
  await request(`${route}/steer`, { message: "legacy" }, 202);
  assert.equal(paramsFor("turn/steer", thread.id).at(-1).expectedTurnId, "replacement");
  await request(`${route}/stop`, {});
  assert.deepEqual(paramsFor("turn/interrupt", thread.id), [{ threadId: thread.id, turnId: "replacement" }]);
});

test("an explicit invalid turn ID cannot fall back to the active turn, while null retains legacy behavior", async () => {
  const { id } = seed("invalid-id", { status: { type: "active" }, turns: [{ id: "live", status: "inProgress" }] });
  const route = `/api/threads/${id}`;
  const before = await request(`${route}/queue`);
  for (const expectedTurnId of ["", false]) {
    await request(`${route}/steer`, { message: "invalid", expectedTurnId }, 422);
    await request(`${route}/stop`, { expectedTurnId }, 422);
  }
  assert.deepEqual(await request(`${route}/queue`), before);
  assert.equal(paramsFor("turn/steer", id).length, 0);
  assert.equal(paramsFor("turn/interrupt", id).length, 0);
  await request(`${route}/steer`, { message: "legacy", expectedTurnId: null }, 202);
  await request(`${route}/stop`, { expectedTurnId: null });
  assert.equal(paramsFor("turn/steer", id)[0].expectedTurnId, "live");
  assert.equal(paramsFor("turn/interrupt", id)[0].turnId, "live");
});

test("turn changes during steering are surfaced without replaying the input on the next turn", async t => {
  const thread = seed("race", { status: { type: "active" }, turns: [{ id: "a", status: "inProgress" }] });
  const route = `/api/threads/${thread.id}`;
  t.mock.method(rpc, "turn/steer", () => {
    thread.turns = [{ id: "b", status: "inProgress" }];
    throw new CodexError("Expected turn a, found b", { error: { code: -32602 } });
  }, { times: 1 });
  const result = await request(`${route}/steer`, { message: "only a", expectedTurnId: "a" }, 409);
  assert.equal(result.sendUnconfirmed, false);
  assert.deepEqual(paramsFor("turn/steer", thread.id).map(p => p.expectedTurnId), ["a"]);
  await request(`${route}/stop`, { expectedTurnId: "b" });
  assert.deepEqual(paramsFor("turn/interrupt", thread.id), [{ threadId: thread.id, turnId: "b" }]);
});

test("resume can reveal a busy thread after a stale idle snapshot", async t => {
  const thread = seed("busy");
  t.mock.method(rpc, "thread/resume", () => ({ thread: { ...thread, status: { type: "active" } } }), { times: 1 });
  const rejection = await request(`/api/threads/${thread.id}/message`, { message: "no second turn" }, 409);
  assert.equal(rejection.sendUnconfirmed, false);
  assert.equal(paramsFor("turn/start", thread.id).length, 0);
});

test("a late terminal event cannot release a newer turn before or after its start reply", async t => {
  for (const timing of ["before", "after"]) {
    const { id } = seed(`late-${timing}`);
    const send = expected => request(`/api/threads/${id}/message`, { message: "write" }, expected);
    const old = () => notify(id, "turn/completed", { id: "previous", status: "completed" });
    if (timing === "before") t.mock.method(rpc, "turn/start", () => {
      old();
      return { turn: { id: "new", status: "inProgress" } };
    }, { times: 1 });
    const { turn } = await send(202);
    if (timing === "after") old();
    await send(409);
    assert.equal(paramsFor("turn/start", id).length, 1);
    notify(id, "turn/completed", { ...turn, status: "completed" });
  }
});

test("completion of the same turn before the start reply must release the writer", async t => {
  const { id } = seed("fast");
  const route = `/api/threads/${id}/message`;
  t.mock.method(rpc, "turn/start", () => {
    notify(id, "turn/completed", { id: "fast-turn", status: "completed" });
    return { turn: { id: "fast-turn", status: "inProgress" } };
  }, { times: 1 });
  await request(route, { message: "quick" }, 202);
  const { turn } = await request(route, { message: "next" }, 202);
  notify(id, "turn/completed", { ...turn, status: "completed" });
});

test("lost creation replies are never replayed and legacy clients cannot mistake a lost first turn for success", async t => {
  const timeout = () => { throw new CodexError("RPC timeout", { code: "CODEX_REQUEST_TIMEOUT" }); };
  const count = paramsFor("thread/start").length;
  const starts = paramsFor("turn/start").length;
  t.mock.method(rpc, "thread/start", timeout, { times: 1 });
  const failed = await request("/api/threads", { prompt: "create", clientUserMessageId: "create-1" }, 502);
  assert.equal(failed.sendUnconfirmed, true);
  assert.equal(paramsFor("thread/start").length, count + 1);
  assert.equal(paramsFor("turn/start").length, starts);
  t.mock.method(rpc, "turn/start", timeout);
  const modern = await request("/api/threads", { prompt: "first", clientUserMessageId: "create-2" }, 201);
  assert.ok(modern.thread.id && modern.sendError && modern.sendUnconfirmed);
  assert.equal(modern.turn, null);
  assert.equal(paramsFor("turn/start", modern.thread.id).length, 1);
  const legacy = await request("/api/threads", { prompt: "legacy" }, 502);
  assert.equal(legacy.sendUnconfirmed, true);
  assert.equal(paramsFor("turn/start").length, starts + 2);
  assert.equal(paramsFor("thread/start").length, count + 3);
});

test("a timeout remains unconfirmed across delayed terminal events until idle is confirmed", async t => {
  const { id } = seed("uncertain");
  const route = `/api/threads/${id}/message`;
  t.mock.method(rpc, "turn/start", () => {
    throw new CodexError("turn/start timed out", { code: "CODEX_REQUEST_TIMEOUT" });
  }, { times: 1 });
  const failed = await request(route, { message: "maybe accepted" }, 502);
  assert.equal(failed.sendUnconfirmed, true);
  await request(route, { message: "duplicate" }, 409);
  notify(id, "turn/completed", { id: "previous", status: "completed" });
  await request(route, { message: "still uncertain" }, 409);
  assert.equal(paramsFor("turn/start", id).length, 1);
  peer.onMessage(JSON.stringify({ method: "thread/status/changed", params: { threadId: id, status: { type: "idle" } } }));
  const { turn } = await request(route, { message: "explicit next turn" }, 202);
  notify(id, "turn/completed", { ...turn, status: "completed" });
});

test("a child identified in the hierarchy or on resume stays read-only with incomplete read metadata", async t => {
  const parent = seed("listed-parent", { cwd: "/fixture-project" });
  const child = seed("listed-child");
  const listed = { ...child, parentThreadId: parent.id };
  t.mock.method(rpc, "thread/list", () => ({ data: [parent, listed] }));
  await request("/api/projects");
  const route = `/api/threads/${child.id}`;
  assert.equal((await request(route)).thread.canAcceptDirectInput, false);
  await request(`${route}/message`, { message: "blocked" }, 403);
  await request(`${route}/queue`, { action: "pause" }, 403);
  assert.equal(paramsFor("thread/resume", child.id).length, 0);
  const resumed = seed("resume-child");
  t.mock.method(rpc, "thread/resume", () => ({ thread: { ...resumed, canAcceptDirectInput: false } }));
  await request(`/api/threads/${resumed.id}/message`, { message: "blocked" }, 403);
  await request(`/api/threads/${resumed.id}/message`, { message: "retry immediately" }, 403);
  assert.equal(paramsFor("turn/start", resumed.id).length, 0);
});

test("paginated turn controls use just the latest header and a stale read cannot replace a live notification", async t => {
  const { id } = seed("header", { historyMode: "paginated", status: { type: "active" },
    turns: [{ id: "active", status: "inProgress" }] });
  const route = `/api/threads/${id}`;
  await request(`${route}/steer`, { message: "steer", expectedTurnId: "active" }, 202);
  assert.equal(paramsFor("thread/items/list", id).length, 0);
  const before = await request(`${route}/queue`);
  t.mock.method(rpc, "thread/turns/list", () => {
    notify(id, "turn/started", { id: "replacement", status: "inProgress" });
    return { data: [{ id: "active", status: "inProgress" }] };
  });
  await request(`${route}/stop`, { expectedTurnId: "active" }, 409);
  assert.equal(peer.getActiveTurn(id), "replacement");
  assert.equal(paramsFor("turn/interrupt", id).length, 0);
  assert.deepEqual(await request(`${route}/queue`), before);
});

test("idle and unloaded threads with stale history cannot be stopped or steered", async () => {
  for (const type of ["idle", "notLoaded", "systemError"]) {
    const { id } = seed(`inactive-${type}`, { status: { type }, turns: [{ id: "old", status: "inProgress" }] });
    const route = `/api/threads/${id}`;
    const before = await request(`${route}/queue`);
    await request(`${route}/stop`, {}, 409);
    await request(`${route}/steer`, { message: "old" }, 409);
    assert.deepEqual(await request(`${route}/queue`), before);
    assert.equal(paramsFor("turn/interrupt", id).length, 0);
    assert.equal(paramsFor("turn/steer", id).length, 0);
  }
});

test("a history read begun before a lost write cannot clear its ownership", async t => {
  const thread = seed("late-read");
  const route = `/api/threads/${thread.id}`;
  const started = Promise.withResolvers();
  const finish = Promise.withResolvers();
  t.mock.method(rpc, "thread/read", async () => {
    started.resolve();
    await finish.promise;
    return { thread };
  }, { times: 1 });
  const reading = request(route);
  await started.promise;
  t.mock.method(rpc, "turn/start", () => { throw new CodexError("timed out"); }, { times: 1 });
  const lost = await request(`${route}/message`, { message: "lost" }, 502);
  assert.equal(lost.sendUnconfirmed, true);
  finish.resolve();
  await reading;
  await request(`${route}/message`, { message: "still pending" }, 409);
  assert.equal(paramsFor("turn/start", thread.id).length, 1);
  await request(route);
  const { turn } = await request(`${route}/message`, { message: "next" }, 202);
  notify(thread.id, "turn/completed", { ...turn, status: "completed" });
});

test("the start reply identifies which early turn events belong to this submission", async t => {
  const { id } = seed("early-events");
  const route = `/api/threads/${id}/message`;
  t.mock.method(rpc, "turn/start", () => {
    notify(id, "turn/started", { id: "previous", status: "inProgress" });
    notify(id, "turn/completed", { id: "previous", status: "completed" });
    return { turn: { id: "current", status: "inProgress" } };
  }, { times: 1 });
  await request(route, { message: "start" }, 202);
  await request(route, { message: "still running" }, 409);
  notify(id, "turn/completed", { id: "current", status: "completed" });
  t.mock.method(rpc, "turn/start", () => {
    notify(id, "turn/completed", { id: "fast", status: "completed" });
    notify(id, "turn/completed", { id: "previous", status: "completed" });
    return { turn: { id: "fast", status: "inProgress" } };
  }, { times: 1 });
  const fast = await request(route, { message: "fast" }, 202);
  assert.equal(fast.turn.status, "completed");
  const next = await request(route, { message: "next" }, 202);
  notify(id, "turn/completed", { ...next.turn, status: "completed" });
});

test("a lost or concurrent create cannot repeat the write with the same client ID", async t => {
  const before = paramsFor("thread/start").length;
  const data = { prompt: "open once", clientUserMessageId: "create-once" };
  const started = Promise.withResolvers();
  const finish = Promise.withResolvers();
  t.mock.method(rpc, "thread/start", async () => {
    started.resolve();
    await finish.promise;
    throw new CodexError("timed out");
  }, { times: 1 });
  const writing = request("/api/threads", data, 502);
  await started.promise;
  try {
    const duplicate = await request("/api/threads", data, 409);
    assert.equal(duplicate.sendUnconfirmed, true);
  } finally {
    finish.resolve();
    await writing;
  }
  await request("/api/threads", data, 409);
  assert.equal(paramsFor("thread/start").length, before + 1);
});

test("duplicate client IDs never resend completed or uncertain messages, but rejected writes can be corrected", async t => {
  const { id } = seed("resend");
  const route = `/api/threads/${id}/message`;
  const data = { message: "once", clientUserMessageId: "send-once" };
  t.mock.method(rpc, "turn/start", () => { throw new CodexError("bad model", { error: { code: -32602 } }); }, { times: 1 });
  await request(route, data, 502);
  const { turn } = await request(route, data, 202);
  assert.equal((await request(route, data, 409)).sendUnconfirmed, true);
  notify(id, "turn/completed", { ...turn, status: "completed" });
  await request(route, data, 409);
  const lost = { ...data, clientUserMessageId: "send-lost" };
  t.mock.method(rpc, "turn/start", () => { throw new CodexError("timed out"); }, { times: 1 });
  await request(route, lost, 502);
  await request(`/api/threads/${id}`);
  await request(route, lost, 409);
  assert.equal(paramsFor("turn/start", id).length, 3);
});

test("queue preconditions do not pause or enqueue against a different turn", async () => {
  const { id } = seed("guarded-queue", { status: { type: "active" }, turns: [{ id: "current", status: "inProgress" }] });
  const route = `/api/threads/${id}/queue`;
  const before = await request(route);
  await request(route, { action: "pause", expectedTurnId: "old" }, 409);
  await request(route, { id: "queue-old", message: "later", expectedTurnId: "old" }, 409);
  await request(route, { action: "pause", expectedTurnId: true }, 422);
  assert.deepEqual(await request(route), before);
  const paused = await request(route, { action: "pause", expectedTurnId: "current" });
  assert.equal(paused.paused, true);
});

test("stale interrupt rejection and transport failures are distinct and never retried", async t => {
  const { id } = seed("stale-interrupt", { status: { type: "active" }, turns: [{ id: "t", status: "inProgress" }] });
  const route = `/api/threads/${id}`;
  t.mock.method(rpc, "turn/interrupt", () => { throw new CodexError("No active turn", { error: { code: -32602 } }); }, { times: 1 });
  assert.equal((await request(`${route}/stop`, { expectedTurnId: "t" }, 409)).sendUnconfirmed, false);
  t.mock.method(rpc, "turn/interrupt", () => { throw new CodexError("socket closed"); });
  assert.equal((await request(`${route}/stop`, { expectedTurnId: "t" }, 502)).sendUnconfirmed, true);
  assert.deepEqual(paramsFor("turn/interrupt", id).map(p => p.turnId), ["t", "t"]);
  t.mock.method(rpc, "turn/steer", () => { throw new CodexError("connection not found"); }, { times: 1 });
  const data = { message: "steer", expectedTurnId: "t", clientUserMessageId: "steer-once" };
  assert.equal((await request(`${route}/steer`, data, 502)).sendUnconfirmed, true);
  await request(`${route}/steer`, data, 409);
  assert.equal(paramsFor("turn/steer", id).length, 1);
  t.mock.method(rpc, "turn/steer", () => ({ turnId: "unexpected" }));
  const unknown = await request(`${route}/steer`, { ...data, clientUserMessageId: "different-reply" }, 502);
  assert.equal(unknown.sendUnconfirmed, true);
});

test("edits check legacy source IDs and never allow a fork response to overwrite the original", async t => {
  const item = id => ({ type: "userMessage", id, content: [{ type: "text", text: "original" }] });
  const thread = seed("legacy-edit", { turns: [{ id: "target", status: "completed", items: [item("original")] }] });
  const route = `/api/threads/${thread.id}/fork`;
  const data = { message: "edit", clientUserMessageId: "edit-once", position: "before", turnId: "target", sourceItemId: "original" };
  t.mock.method(rpc, "thread/fork", () => ({ thread }));
  await request(route, { ...data, sourceItemId: "different" }, 409);
  thread.turns[0].items.push(item("steer"));
  await request(route, data, 409);
  assert.equal(paramsFor("thread/fork", thread.id).length, 0);
  thread.turns[0].items.pop();
  assert.equal((await request(route, data, 502)).sendUnconfirmed, true);
  await request(route, data, 409);
  assert.equal(paramsFor("thread/fork", thread.id).length, 1);
  assert.equal(paramsFor("turn/start", thread.id).length, 0);
});

test("missing creation identity must not lead to a turn without a target", async t => {
  const before = paramsFor("turn/start").length;
  t.mock.method(rpc, "thread/start", () => ({ thread: {} }));
  const result = await request("/api/threads", { prompt: "open", clientUserMessageId: "missing-id" }, 502);
  assert.equal(result.sendUnconfirmed, true);
  assert.equal(paramsFor("turn/start").length, before);
});

test("real-time turn headers override stale local history and keep queued writes scoped", async t => {
  const { config } = await import("../src/config.js");
  const previous = config.historySource;
  t.after(() => { config.historySource = previous; });
  config.historySource = "cli-local";
  const id = "01a0d7e2-1b3c-7ea1-9c38-3913a8e36001";
  const route = `/api/threads/${id}`;
  const row = (type, payload) => JSON.stringify({ type, payload, timestamp: new Date().toISOString() });
  await fs.mkdir(config.codexSessionsDir, { recursive: true });
  await fs.writeFile(path.join(config.codexSessionsDir, `rollout-local-${id}.jsonl`), [
    row("session_meta", { id, history_mode: "paginated" }),
    row("event_msg", { type: "task_started", turn_id: "old" }),
  ].join("\n"));
  seed(id, { historyMode: "paginated", status: { type: "active" }, turns: [{ id: "replacement", status: "inProgress" }] });
  assert.equal((await request(route)).turns[0].id, "old");
  await request(`${route}/stop`, { expectedTurnId: "old" }, 409);
  await request(`${route}/steer`, { message: "stale", expectedTurnId: "old" }, 409);
  await request(`${route}/steer`, { message: "current", expectedTurnId: "replacement" }, 202);
  assert.deepEqual(paramsFor("turn/steer", id).map(p => p.expectedTurnId), ["replacement"]);
  assert.equal((await request(`${route}/queue`)).paused, false);
});

test("Windows CLI fallback checks local children and attachments before any process launch", async t => {
  const { config } = await import("../src/config.js");
  const previous = config.historySource;
  const platform = Object.getOwnPropertyDescriptor(process, "platform");
  t.after(() => {
    Object.defineProperty(process, "platform", platform);
    config.historySource = previous;
  });
  Object.defineProperty(process, "platform", { value: "win32" });
  config.historySource = "cli-local";
  const id = "01a0d7e2-1b3c-7ea1-9c38-3913a8e36002";
  const route = `/api/threads/${id}`;
  await fs.mkdir(config.codexSessionsDir, { recursive: true });
  await fs.writeFile(path.join(config.codexSessionsDir, `rollout-child-${id}.jsonl`), JSON.stringify({
    type: "session_meta", payload: { id, parent_thread_id: "parent" }, timestamp: new Date().toISOString(),
  }));
  const before = calls.length;
  assert.equal((await request(route)).thread.canAcceptDirectInput, false);
  await request(`${route}/message`, { message: "child" }, 403);
  await request(`${route}/queue`, { action: "pause" }, 403);
  await request(`${route}/stop`, {}, 403);
  await request("/api/threads", { prompt: "missing", files: [{ path: path.join(root, "missing.png") }] }, 422);
  await request("/api/threads", { prompt: "remote", files: [{ kind: "image", url: "https://example.org/image.png" }] }, 422);
  assert.deepEqual(calls.slice(before).filter(call => call.method !== "thread/unsubscribe"), []);
  config.historySource = "api-only";
  const remote = seed("windows-remote", { canAcceptDirectInput: false });
  await request(`/api/threads/${remote.id}/message`, { message: "blocked" }, 403);
  assert.equal(paramsFor("thread/read", remote.id).length, 1);
});

test("input request keys guard reused IDs during upload, preserve numeric RPC IDs and stay out of upstream answers", async t => {
  await request("/api/projects");
  const sent = [];
  t.mock.method(peer, "respondServerRequest", (id, result) => sent.push({ id, result }));
  const ask = threadId => peer.emit("serverRequest", { id: 17, method: "tool/requestUserInput",
    params: { threadId, questions: [{ id: "q" }] } });
  const route = "/api/inputs/17/respond";
  const response = { answers: { q: { answers: ["你好"] } } };
  ask("first");
  const [first] = (await request("/api/inputs")).data;
  assert.equal(first.id, "17");
  assert.equal(first.method, "item/tool/requestUserInput");
  assert.ok(first.requestKey);
  assert.ok(!("rpcId" in first));

  const events = [];
  const stream = Object.assign(new EventEmitter(), {
    writeHead() {},
    write(chunk) {
      const [, name, data] = chunk.match(/event: (.+)\ndata: (.+)\n/);
      events.push({ name, data: JSON.parse(data) });
    },
  });
  t.after(() => stream.emit("close"));
  await handle({ method: "GET", headers: { authorization: "Bearer writes-only" } }, stream, new URL("http://localhost/api/events?view=mobile"));
  assert.deepEqual(events.find(event => event.name === "input/requested").data, first);

  const delayedBody = new Readable({ read() {
    ask("second");
    this.push(JSON.stringify({ ...response, requestKey: first.requestKey }));
    this.push(null);
  } });
  await request(route, delayedBody, 409);
  const [second] = (await request("/api/inputs")).data;
  assert.equal(second.threadId, "second");
  assert.notEqual(second.requestKey, first.requestKey);
  for (const requestKey of [undefined, null, "", first.requestKey]) {
    await request(route, { ...response, requestKey }, 409);
  }
  assert.deepEqual(sent, []);
  peer.emit("notification", { method: "serverRequest/resolved", params: { requestId: 17, threadId: "first" } });
  assert.deepEqual((await request("/api/inputs")).data, [second]);
  await request(route, { ...response, requestKey: second.requestKey });
  assert.deepEqual(sent, [{ id: 17, result: response }]);
  assert.deepEqual((await request("/api/inputs")).data, []);
  await request(route, response, 409);
  ask("second");
  const [next] = (await request("/api/inputs")).data;
  assert.notEqual(next.requestKey, second.requestKey);
  await request(route, { ...response, requestKey: second.requestKey }, 409);
  assert.equal(sent.length, 1);
  await request(route, { ...response, requestKey: next.requestKey });
  assert.equal(sent.length, 2);
  ask("resolved");
  peer.emit("notification", { method: "serverRequest/resolved", params: { requestId: 17, threadId: "resolved" } });
  ask("disconnected");
  peer.emit("disconnected");
  const keys = name => events.filter(event => event.name === name).map(event => event.data.requestKey);
  assert.deepEqual(keys("input/resolved"), keys("input/requested"));
  assert.equal(keys("input/resolved").length, 5);
  assert.ok(events.every(event => !("rpcId" in event.data)));
});

test("an approval ID reused for an elicitation cannot receive the previous approval decision", async t => {
  await request("/api/projects");
  const sent = [];
  t.mock.method(peer, "respondServerRequest", (id, result) => sent.push({ id, result }));
  peer.emit("serverRequest", { id: "43", method: "item/commandExecution/requestApproval", params: { threadId: "a" } });
  const [approval] = (await request("/api/approvals")).data;
  peer.emit("serverRequest", { id: "43", method: "mcpServer/elicitation/request", params: { threadId: "b" } });
  await request("/api/approvals/43/respond", { decision: "accept", requestKey: approval.requestKey }, 409);
  const [input] = (await request("/api/inputs")).data;
  assert.notEqual(approval.requestKey, input.requestKey);
  await request("/api/inputs/43/respond", { action: "decline" }, 409);
  await request("/api/inputs/43/respond", { action: "decline", requestKey: approval.requestKey }, 409);
  await request("/api/inputs/43/respond", { action: "decline", requestKey: input.requestKey });
  assert.deepEqual(sent, [{ id: "43", result: { action: "decline" } }]);
});

const switchAccount = () => peer.emit("notification", { method: "account/updated", params: {} });

test("a stale directory header rejects old requests before opening a thread or uploading a prompt", async () => {
  const route = "/api/threads";
  const old = (await request("/api/projects")).directoryScope;
  switchAccount();
  const current = (await request("/api/projects")).directoryScope;
  assert.notEqual(current, old);
  assert.equal((await request("/api/threads", undefined, 409, old)).data, undefined);
  const count = calls.length;
  const refused = await request(route, { prompt: "old", cwd: root }, 409, old);
  assert.equal(refused.sendUnconfirmed, false);
  assert.equal(calls.length, count);
  const created = await request(route, { prompt: "new", cwd: root }, 201, current);
  notify(created.thread.id, "turn/completed", { ...created.turn, status: "completed" });
});

test("a remote account switch during resume never delivers the old prompt", async t => {
  const thread = seed("resume-switch");
  t.mock.method(rpc, "thread/resume", () => {
    switchAccount();
    return { thread };
  }, { times: 1 });
  const result = await request("/api/threads/" + thread.id + "/message",
    { message: "keep in draft", clientUserMessageId: "resume-switch-1" }, 409);
  assert.equal(result.sendUnconfirmed, false);
  assert.equal(paramsFor("turn/start", thread.id).length, 0);
});

test("an identity change during fork creation cannot submit an edit to the next account", async t => {
  const thread = seed("edit-switch");
  const branch = seed("retired-edit");
  t.mock.method(rpc, "thread/fork", () => {
    switchAccount();
    return { thread: branch };
  }, { times: 1 });
  const result = await request("/api/threads/" + thread.id + "/fork",
    { message: "private edit", turnId: "turn", position: "before", clientUserMessageId: "fork-switch-1" }, 409);
  assert.equal(result.sendUnconfirmed, true);
  assert.equal(result.thread, undefined);
  assert.equal(paramsFor("turn/start", branch.id).length, 0);
});

test("a turn acknowledged after the directory changes is not replayed or returned to the new account", async t => {
  const thread = seed("late-ack");
  t.mock.method(rpc, "turn/start", () => {
    switchAccount();
    return { turn: { id: "retired", status: "inProgress" } };
  }, { times: 1 });
  const route = "/api/threads/" + thread.id + "/message";
  const payload = { message: "once", clientUserMessageId: "late-ack-1" };
  const result = await request(route, payload, 409);
  assert.equal(result.sendUnconfirmed, true);
  assert.equal(result.turn, undefined);
  assert.doesNotMatch(JSON.stringify(result), /retired/);
  await request(route, payload, 409);
  assert.equal(paramsFor("turn/start", thread.id).length, 1);
  notify(thread.id, "turn/completed", { id: "retired", status: "completed" });
});

test("a queued turn acknowledged after an account switch retains its ID only in the old journal", async t => {
  const thread = seed("private-ack", { cwd: "/example" });
  const route = "/api/threads/" + thread.id + "/queue";
  const scope = (await request("/api/projects")).directoryScope;
  t.mock.method(rpc, "thread/list", () => ({ data: [thread] }));
  t.mock.method(rpc, "turn/start", () => {
    switchAccount();
    return { turn: { id: "retired-private-turn", status: "completed" } };
  }, { times: 1 });
  await request(route, { id: "private-ack-1", message: "send once" }, 202, scope);
  let saved;
  for (let attempt = 0; attempt < 80; attempt++) {
    saved = JSON.parse(await fs.readFile(path.join(root, "message-queue.json"), "utf8")).threads[thread.id];
    if (saved.items[0].status === "unconfirmed") break;
    await new Promise(resolve => setTimeout(resolve, 10));
  }
  assert.equal(saved.scope, scope);
  assert.equal(saved.items[0].status, "unconfirmed");
  assert.equal(saved.items[0].turnId, "retired-private-turn");
  const snapshot = await request(route);
  assert.equal(snapshot.paused, true);
  assert.equal(snapshot.items[0].turnId, null);
  assert.doesNotMatch(JSON.stringify(snapshot), /retired-private-turn|privateTurnId/);
  await request(route, { action: "resume" }, 409);
  assert.equal(paramsFor("turn/start", thread.id).length, 1);
});

test("after an account change, a detached queue requires a visible root and an explicit resume", async t => {
  const thread = seed("held-queue", { cwd: "/example", status: { type: "active" } });
  const route = "/api/threads/" + thread.id + "/queue";
  const old = (await request("/api/projects")).directoryScope;
  const body = { id: "held-queue-1", message: "held draft", directoryScope: "client supplied" };
  await request(route, body, 202, old);
  switchAccount();
  thread.status = { type: "idle" };
  notify(thread.id, "turn/completed", { id: "earlier", status: "completed" });
  assert.equal((await request(route, undefined, 409)).items, undefined);
  await request(route, { action: "resume" }, 409);
  assert.equal(paramsFor("turn/start", thread.id).length, 0);
  t.mock.method(rpc, "thread/list", params => {
    assert.equal(params.currentAccountOnly, true);
    assert.deepEqual(params.includedThreadIds, [thread.id]);
    assert.equal(params.archived, false);
    return { data: [thread] };
  });
  const paused = await request(route);
  assert.equal(paused.paused, true);
  assert.equal(paused.items[0].body.message, "held draft");
  assert.equal(paused.items[0].body.directoryScope, undefined);
  await request(route, { ...body, id: "held-queue-2" }, 409);
  assert.equal(paramsFor("turn/start", thread.id).length, 0);
  const result = await request(route, { action: "resume" });
  assert.equal(result.paused, false);
  for (let attempt = 0; attempt < 80; attempt++) {
    if ((await request(route)).items[0].status === "running") break;
    await new Promise(resolve => setTimeout(resolve, 10));
  }
  assert.deepEqual(paramsFor("turn/start", thread.id).map(turn => turn.clientUserMessageId), [body.id]);
  const active = (await request(route)).items[0];
  assert.equal(active.status, "running");
  notify(thread.id, "turn/completed", { id: active.turnId, status: "completed" });
});

test("a directory reset while an enqueue body uploads leaves the journal empty", async () => {
  const thread = seed("slow-queue", { cwd: "/example" });
  const route = "/api/threads/" + thread.id + "/queue";
  const upload = Readable.from((async function*() {
    yield '{"message":"old draft",';
    switchAccount();
    yield '"id":"old-queue-1"}';
  })());
  await request(route, upload, 409);
  assert.deepEqual((await request(route)).items, []);
  assert.equal(paramsFor("turn/start", thread.id).length, 0);
});

test("a queued prompt already claimed before a resume switches account never starts a turn", async t => {
  const thread = seed("claimed-queue", { cwd: "/example" });
  const route = "/api/threads/" + thread.id + "/queue";
  t.mock.method(rpc, "thread/resume", () => {
    switchAccount();
    return { thread };
  }, { times: 1 });
  t.mock.method(rpc, "thread/list", () => ({ data: [thread] }));
  await request(route, { id: "claimed-item", message: "held message" }, 202);
  for (let attempt = 0; attempt < 80 && !paramsFor("thread/resume", thread.id).length; attempt++) {
    await new Promise(resolve => setTimeout(resolve, 10));
  }
  assert.equal(paramsFor("thread/resume", thread.id).length, 1);
  const queue = await request(route);
  assert.equal(queue.paused, true);
  assert.equal(queue.items[0].body.message, "held message");
  assert.equal(queue.items[0].status, "unconfirmed");
  await request(route, { action: "resume" }, 409);
  assert.equal(paramsFor("turn/start", thread.id).length, 0);
});
test("a mixed-provider request cannot submit to a retired directory or reveal a late result", async t => {
  const { config } = await import("../src/config.js");
  const { QwenProvider } = await import("../src/qwen-provider.js");
  const providers = config.providers;
  t.after(() => { config.providers = providers; });
  await request("/api/projects");
  config.providers = ["codex", "qwen"];
  const invoke = t.mock.method(QwenProvider.prototype, "startThread", async () => {
    switchAccount();
    return { thread: { id: "retired-provider" }, turn: { id: "retired-turn" } };
  });
  const payload = { prompt: "held", provider: "qwen", noProject: true, clientUserMessageId: "mixed-host-1" };
  const body = Readable.from((async function* () {
    yield "{";
    switchAccount();
    yield JSON.stringify(payload).slice(1);
  })());
  assert.equal((await request("/api/threads", body, 409)).thread, undefined);
  assert.equal(invoke.mock.callCount(), 0);
  const result = await request("/api/threads", payload, 409);
  assert.equal(result.sendUnconfirmed, true);
  assert.doesNotMatch(JSON.stringify(result), /retired-provider|retired-turn/);
  await request("/api/threads", payload, 409);
  assert.equal(invoke.mock.callCount(), 1);
});

test("archival during a queued writer resume cannot race a turn start", async t => {
  const thread = seed("queued-archive", { cwd: "/example" });
  const route = "/api/threads/" + thread.id + "/queue";
  t.mock.method(rpc, "thread/list", () => ({ data: [thread] }));
  t.mock.method(rpc, "thread/resume", () => {
    peer.onMessage(JSON.stringify({ method: "thread/archived", params: { threadId: thread.id } }));
    return { thread };
  });
  await request(route, { id: "archive-race", message: "held" }, 202);
  let queue;
  for (let i = 0; i < 100; i++) {
    queue = await request(route);
    if (queue.items[0].status === "blocked") break;
    await new Promise(resolve => setTimeout(resolve, 5));
  }
  assert.equal(paramsFor("thread/resume", thread.id).length, 1);
  assert.equal(paramsFor("turn/start", thread.id).length, 0);
  assert.equal(queue.items[0].body.message, "held");
  assert.equal(queue.items[0].status, "blocked");
  assert.equal(queue.paused, true);
});

test("a mismatched read or resume cannot authorize a write or a retry", async t => {
  for (const method of ["thread/read", "thread/resume"]) {
    const source = seed(method === "thread/read" ? "bad-read" : "bad-resume");
    const mismatch = t.mock.method(rpc, method, () => ({ thread: { ...source, id: "another" } }));
    for (let attempt = 0; attempt < 2; attempt++) {
      const response = await request("/api/threads/" + source.id + "/message", { message: "do not send" }, 409);
      assert.equal(response.sendUnconfirmed, false);
    }
    assert.equal(paramsFor("turn/start", source.id).length, 0);
    mismatch.mock.restore();
  }
});
