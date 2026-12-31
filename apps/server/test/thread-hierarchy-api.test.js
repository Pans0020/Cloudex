import test, { after } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs/promises";
import { EventEmitter } from "node:events";
import os from "node:os";
import path from "node:path";

const root = await fs.mkdtemp(path.join(os.tmpdir(), "cloudex-hierarchy-api-"));
Object.assign(process.env, { AUTH_TOKEN: "fixture-only", CLOUDEX_AGENT_PROVIDER: "codex", CLOUDEX_HISTORY_SOURCE: "api-only",
  CLOUDEX_STATE_DIR: root, CODEX_HOME: root, CODEX_SESSIONS_DIR: path.join(root, "sessions"), CODEX_BIN: "/not-a-real-codex" });
const { CodexClient } = await import("../src/codex-client.js");
const { handle } = await import("../src/server.js");
after(() => fs.rm(root, { recursive: true, force: true }));
const req = { method: "GET", headers: { authorization: "Bearer fixture-only" } };
async function get(route) {
  const res = new EventEmitter();
  const chunks = [];
  res.writeHead = status => { res.status = status; };
  res.write = chunk => chunks.push(chunk);
  res.end = chunk => { if (chunk) chunks.push(chunk); };
  await handle(req, res, new URL(`http://localhost${route}`));
  assert.equal(res.status, 200);
  return JSON.parse(chunks.join(""));
}
const main = { id: "main", cwd: "/fixture-project", status: { type: "idle" }, updatedAt: 1 };
const child = (id, status = { type: "notLoaded" }) => ({ id, cwd: "/different-child-cwd", parentThreadId: "main",
  source: { subAgent: { thread_spawn: { parent_thread_id: "main", depth: 1, agent_nickname: id } } }, status, updatedAt: 1 });

test("remote directories change scope across an account reset, including a missed mobile event", async t => {
  let peer;
  t.mock.method(CodexClient.prototype, "request", async function(method, params) {
    peer = this;
    assert.equal(method, "thread/list");
    return { data: params.archived ? [] : [main] };
  });
  const frames = [];
  async function open() {
    const stream = new EventEmitter();
    stream.writeHead = () => {};
    stream.write = value => {
      const [, name, payload] = value.match(/^event: (.+)\ndata: (.+)\n\n$/);
      frames.push({ name, payload: JSON.parse(payload) });
    };
    await handle(req, stream, new URL("http://localhost/api/events?view=mobile"));
    return stream;
  }
  const first = await get("/api/projects");
  assert.match(first.directoryScope, /^[a-f0-9-]{36}$/);
  const stream = await open();
  try {
    assert.equal(frames[0].name, "ready");
    assert.equal(frames[0].payload.directoryScope, first.directoryScope);
    const change = { method: "account/updated", params: { private: "never-disclose" } };
    peer.emit("notification", change);
    const reset = frames.find(frame => frame.name === "threads/changed" && frame.payload.reason === "account-reset");
    assert.deepEqual(reset.payload.projects, []);
    assert.equal(reset.payload.total, 0);
    assert.notEqual(reset.payload.directoryScope, first.directoryScope);
    assert.ok(!JSON.stringify(frames).includes("never-disclose"));
    assert.equal((await get("/api/projects")).directoryScope, reset.payload.directoryScope);
    stream.emit("close");
    frames.length = 0;
    peer.emit("notification", change);
    const reopened = await open();
    try {
      const next = frames[0].payload.directoryScope;
      assert.notEqual(next, reset.payload.directoryScope);
      assert.equal((await get("/api/projects")).directoryScope, next);
      peer.emit("disconnected");
      const retired = frames.at(-1);
      assert.equal(retired.name, "threads/changed");
      assert.equal(retired.payload.reason, "control-disconnected");
      assert.deepEqual(retired.payload.projects, []);
      assert.notEqual(retired.payload.directoryScope, next);
      assert.equal((await get("/api/projects")).directoryScope, retired.payload.directoryScope);
    } finally { reopened.emit("close"); }
  } finally { stream.emit("close"); }
});

test("a GET that began before a remote account change cannot publish a directory", async t => {
  let changed = false;
  t.mock.method(CodexClient.prototype, "request", async function(method, params) {
    assert.equal(method, "thread/list");
    if (params.archived) return { data: [] };
    if (!changed) {
      changed = true;
      this.emit("notification", { method: "account/updated", params: {} });
      return { data: [main] };
    }
    return { data: [{ ...main, id: "new" }] };
  });
  await assert.rejects(get("/api/projects"), { status: 409 });
  const fresh = await get("/api/projects");
  assert.deepEqual(fresh.data.flatMap(group => group.threads.map(thread => thread.id)), ["new"]);
});

test("API lists explicitly fetch child source kinds, paginate, and retain archived children", async t => {
  const requests = [];
  const statuses = { done: "completed", failed: "failed", interrupted: "interrupted", archived: "completed" };
  t.mock.method(CodexClient.prototype, "request", async (method, params) => {
    requests.push({ method, params });
    if (method === "thread/list") {
      assert.ok(params.sourceKinds.includes("subAgentThreadSpawn"));
      if (params.archived) return { data: [child("archived")], nextCursor: null };
      if (!params.cursor) return { data: [main, child("done"), child("waiting", { type: "active", activeFlags: ["waitingOnUserInput"] })], nextCursor: "second" };
      return { data: [child("failed"), child("interrupted"), { ...child("orphan"), parentThreadId: "missing" }, { id: "fork", forkedFromId: "main", cwd: "/fixture-project", updatedAt: 2 }], nextCursor: null };
    }
    if (method === "thread/turns/list") {
      assert.equal(params.limit, 1);
      assert.equal(params.itemsView, "notLoaded");
      return { data: [{ id: "latest", status: statuses[params.threadId] }] };
    }
    if (method === "thread/read") return { thread: params.threadId === "main" ? { ...main, turns: [] } : { ...child(params.threadId), turns: [{ id: "latest", status: statuses[params.threadId], items: [] }] } };
    throw new Error(`unexpected ${method}`);
  });
  const projects = await get("/api/projects");
  assert.equal(projects.total, 2);
  assert.equal(projects.data.length, 1, "children in another cwd cannot become a project");
  const parent = projects.data[0].threads.find(thread => thread.id === "main");
  assert.deepEqual(Object.fromEntries(parent.subagents.map(thread => [thread.id, thread.agentStatus])),
    { archived: "completed", done: "completed", failed: "failed", interrupted: "interrupted", waiting: "waiting" });
  assert.ok(!requests.some(request => request.params.threadId === "orphan"), "hidden orphans do not trigger lifecycle history reads");
  const lifecycleReads = requests.filter(request => request.method === "thread/turns/list").length;
  assert.equal(lifecycleReads, 4);
  await get("/api/projects");
  assert.equal(requests.filter(request => request.method === "thread/turns/list").length, lifecycleReads, "unchanged children reuse the small lifecycle result");
  assert.equal((await get("/api/threads/main")).thread.subagents.length, 5);
  const detail = await get("/api/threads/done");
  assert.equal(detail.thread.parentThreadId, "main");
  assert.equal(detail.thread.canAcceptDirectInput, false);
  assert.equal(detail.turns[0].status, "completed");
});

test("concurrent list consumers share a scan and the next refresh sees edits", async t => {
  let calls = 0;
  let updatedAt = 1;
  t.mock.method(CodexClient.prototype, "request", async (method, params) => {
    assert.equal(method, "thread/list");
    calls++;
    return { data: params.archived ? [] : [{ ...main, updatedAt }] };
  });
  const [projects, threads, duplicate] = await Promise.all([get("/api/projects"), get("/api/threads"), get("/api/projects")]);
  assert.equal(calls, 2, "one active listing and one archived child listing");
  assert.deepEqual(projects, duplicate);
  assert.equal(threads.data[0].id, main.id);
  updatedAt = 2;
  assert.equal((await get("/api/projects")).data[0].threads[0].updatedAt, 2);
  assert.equal(calls, 4);
});

test("remote paginated parents discover untitled child threads via the ancestor filter", async t => {
  const parent = { ...main, historyMode: "paginated" };
  t.mock.method(CodexClient.prototype, "request", async (method, params) => {
    if (method === "thread/list") {
      assert.equal(params.currentAccountOnly, true);
      if (params.ancestorThreadId === parent.id) return { data: [child("hidden")] };
      return { data: params.archived ? [] : [parent] };
    }
    if (method === "thread/turns/list") return { data: [{ status: "completed" }] };
    throw new Error("unexpected request");
  });
  const projects = await get("/api/projects");
  assert.equal(projects.total, 1);
  assert.equal(projects.data[0].threads[0].subagents[0].id, "hidden");
});

test("a partial child row keeps its live state and uses an explicit remote spawn relationship", async t => {
  const parent = { ...main, id: "remote-parent", historyMode: "paginated" };
  const linked = (id, sourceParent) => ({ id, source: { subAgent: { thread_spawn: { parent_thread_id: sourceParent } } } });
  const live = { type: "active", activeFlags: ["waitingOnApproval"] };
  let peer;
  t.mock.method(CodexClient.prototype, "request", async function(method, params) {
    peer = this;
    if (method === "thread/read") return { thread: { ...linked(params.threadId, "new-parent"), status: live, turns: [] } };
    assert.equal(method, "thread/list");
    if (params.archived) return { data: [] };
    if (params.ancestorThreadId) return { data: [linked("waiting", parent.id), linked("fork", parent.id)] };
    return { data: [parent, { id: "waiting", source: "subAgent", status: live },
      { id: "fork", cwd: parent.cwd, source: "cli", forkedFromId: parent.id }] };
  });
  t.after(() => peer?.emit("disconnected"));
  const rows = (await get("/api/projects")).data.flatMap(project => project.threads);
  assert.deepEqual(rows.map(row => row.id).sort(), ["fork", parent.id]);
  const children = rows.find(row => row.id === parent.id).subagents;
  assert.deepEqual(children.map(row => [row.id, row.agentStatus, row.canAcceptDirectInput]), [["waiting", "waiting", false]]);
  const detail = await get("/api/threads/waiting");
  assert.equal(detail.thread.parentThreadId, "new-parent", "newer detail carries a nested, explicit parent");
});

test("retired account pages stop before paging further or caching stale descendants", async t => {
  const parent = { ...main, id: "account-root", historyMode: "paginated" };
  let peer, reset = true;
  const cursors = [];
  t.mock.method(CodexClient.prototype, "request", async function(method, params) {
    peer = this;
    assert.equal(method, "thread/list");
    if (params.cursor) cursors.push(params.cursor);
    if (params.archived) return { data: [] };
    if (!params.ancestorThreadId) return { data: [parent] };
    if (reset) {
      reset = false;
      this.emit("notification", { method: "account/updated", params: {} });
      return { data: [{ id: "old", parentThreadId: parent.id }], nextCursor: "retired" };
    }
    return { data: [] };
  });
  t.after(() => peer?.emit("disconnected"));
  await assert.rejects(get("/api/projects"), { status: 409 });
  assert.deepEqual((await get("/api/projects")).data[0].threads[0].subagents, []);
  assert.deepEqual(cursors, []);
});

test("a millisecond spawn receipt cannot put a completed same-second child back into pending", async t => {
  const now = Math.floor(Date.now() / 1000);
  const parent = { ...main, id: "parent", updatedAt: now };
  const worker = { id: "quick", parentThreadId: parent.id, updatedAt: now, status: { type: "active" } };
  let peer;
  let final = "completed";
  t.mock.method(CodexClient.prototype, "request", async function(method, params) {
    peer = this;
    if (method === "thread/list") return { data: params.archived ? [] : [parent, worker] };
    if (method === "thread/read") return { thread: { ...worker, historyMode: "paginated" } };
    if (method === "thread/turns/list") return { data: [{ id: "last", status: final, completedAt: now }] };
    if (method === "thread/items/list") return { data: [] };
    throw new Error(method);
  });
  t.after(() => peer?.emit("disconnected"));
  const state = async () => (await get("/api/projects")).data[0].threads[0].subagents[0].agentStatus;
  const spawn = () => peer.emit("notification", { method: "item/completed", params: {
    threadId: parent.id, completedAtMs: now * 1000 + 631,
    item: { type: "collabAgentToolCall", agentsStates: { quick: { status: "pendingInit" } } },
  } });
  assert.equal(await state(), "active");
  spawn();
  assert.equal(await state(), "active");
  worker.status = { type: "idle" };
  assert.equal(await state(), "completed");
  spawn(); // A duplicate can also arrive after the child has finished.
  assert.equal(await state(), "completed");
  assert.equal((await get("/api/threads/quick")).thread.agentStatus, "completed");
  worker.status = { type: "active" };
  assert.equal(await state(), "active");
  worker.status = { type: "idle" };
  final = "failed";
  assert.equal(await state(), "failed", "a restart in the same second invalidates the cached terminal state");
});

test("a remote child that restarts between polls in one second gets one shared boundary recheck", async t => {
  const second = Math.floor(Date.now() / 1000);
  let now = second * 1000 + 800, peer, reads = 0;
  const worker = { ...child("between", { type: "idle" }), updatedAt: second };
  t.mock.method(Date, "now", () => now);
  t.mock.method(CodexClient.prototype, "request", async function(method, params) {
    peer = this;
    if (method === "thread/list") return { data: params.archived ? [] : [main, worker] };
    assert.equal(method, "thread/turns/list");
    return { data: [{ id: "turn-" + (++reads), status: reads === 1 ? "completed" : "failed", completedAt: second }] };
  });
  t.after(() => peer?.emit("disconnected"));
  const state = async () => (await get("/api/projects")).data[0].threads[0].subagents[0].agentStatus;
  assert.equal(await state(), "completed");
  now += 199;
  assert.equal(await state(), "completed");
  assert.equal(reads, 1);
  // Another client ran a short turn without sending this phone an active event.
  now++;
  assert.deepEqual(await Promise.all([state(), state()]), ["failed", "failed"]);
  now += 60000;
  assert.equal(await state(), "failed");
  assert.equal(reads, 2);
});

test("an earlier parent failure cannot return after an observed restart and a same-second success", async t => {
  const second = Math.floor(Date.now() / 1000);
  const worker = { ...child("retry", { type: "active" }), updatedAt: second };
  let peer, final = "completed";
  t.mock.method(CodexClient.prototype, "request", async function(method, params) {
    peer = this;
    if (method === "thread/list") return { data: params.archived ? [] : [main, worker] };
    assert.equal(method, "thread/turns/list");
    return { data: [{ id: "retry-turn", status: final }] };
  });
  t.after(() => peer?.emit("disconnected"));
  const state = async () => (await get("/api/projects")).data[0].threads[0].subagents[0].agentStatus;
  const notify = (kind, ms) => peer.emit("notification", { method: "item/completed", params: {
    threadId: main.id, completedAtMs: second * 1000 + ms,
    item: { type: "collabAgentToolCall", agentsStates: { retry: { status: kind } } },
  } });
  assert.equal(await state(), "active");
  notify("errored", 100);
  peer.emit("notification", { method: "turn/started", params: { threadId: worker.id, turn: { id: "retry-turn" } } });
  assert.equal(await state(), "active");
  worker.status = { type: "idle" };
  assert.equal(await state(), "completed");
  notify("errored", 100);
  assert.equal(await state(), "completed", "a delayed duplicate is no newer than the child's own result");
  notify("running", 1050);
  assert.equal(await state(), "active", "a newer parent start must still surface");
  worker.updatedAt = second + 1.2;
  assert.equal(await state(), "completed");
  notify("running", 1300);
  assert.equal(await state(), "active", "retain subsecond precision when it is available");

  // A stale failure must not reappear while the restarted turn is persisting.
  worker.updatedAt = second + 2;
  worker.status = { type: "active" };
  notify("errored", 2100);
  assert.equal(await state(), "active");
  final = "inProgress";
  worker.status = { type: "idle" };
  assert.equal(await state(), "unknown");
  // Conversely, a delayed active snapshot cannot discard a newer outcome.
  worker.status = { type: "active" };
  notify("errored", 3100);
  assert.equal(await state(), "active");
  worker.status = { type: "idle" };
  assert.equal(await state(), "failed");
});

test("an idle child with an inconclusive last turn is checked again without a timestamp change", async t => {
  let now = Date.now(), peer, reads = 0;
  t.mock.method(Date, "now", () => now);
  t.mock.method(CodexClient.prototype, "request", async function(method, params) {
    peer = this;
    if (method === "thread/list") return { data: params.archived ? [] : [main, child("lag", { type: "idle" })] };
    assert.equal(method, "thread/turns/list");
    return { data: [{ id: "end", status: ++reads === 1 ? "inProgress" : "completed" }] };
  });
  t.after(() => peer?.emit("disconnected"));
  const status = async () => (await get("/api/projects")).data[0].threads[0].subagents[0].agentStatus;
  assert.equal(await status(), "unknown");
  assert.equal(await status(), "unknown");
  assert.equal(reads, 1);
  now += 1100;
  assert.equal(await status(), "completed");
  now += 12000;
  assert.equal(await status(), "completed");
  assert.equal(reads, 2);
});

test("cold child details use the latest turn even when opening an older page", async t => {
  const recent = { id: "recent", status: "interrupted", items: [] };
  const past = { id: "past", status: "completed", items: [] };
  let peer;
  t.mock.method(CodexClient.prototype, "request", async function(method, params) {
    peer = this;
    if (method === "thread/read") return { thread: { ...child(params.threadId), historyMode: params.threadId,
      turns: params.includeTurns ? [past, recent] : [] } };
    if (method === "thread/turns/list") return { data: [recent, past] };
    if (method === "thread/items/list") return { data: [] };
    throw new Error(method);
  });
  t.after(() => peer?.emit("disconnected"));
  for (const mode of ["paginated", "legacy"]) {
    const page = await get("/api/threads/" + mode + "?before=recent&limit=1");
    assert.deepEqual(page.turns.map(row => row.id), ["past"]);
    assert.equal(page.thread.agentStatus, "interrupted");
    assert.equal(page.thread.canAcceptDirectInput, false);
    assert.equal(page.latestTurnStatus, undefined);
  }
});

test("a change of account during a child detail stops the old item cursor", async t => {
  const calls = [];
  let peer;
  t.mock.method(CodexClient.prototype, "request", async function(method, params) {
    peer = this;
    calls.push(method);
    if (method === "thread/read") return { thread: { ...child("switch"), historyMode: "paginated" } };
    if (method === "thread/turns/list") {
      this.emit("notification", { method: "account/updated", params: {} });
      return { data: [{ id: "turn", status: "completed" }] };
    }
    return { data: [] };
  });
  t.after(() => peer?.emit("disconnected"));
  await assert.rejects(get("/api/threads/switch"), { status: 409 });
  assert.deepEqual(calls, ["thread/read", "thread/turns/list"]);
});

test("native paging consumes opaque cursors, fetches only visible items, and preserves same-turn steers", async t => {
  const requested = [];
  t.mock.method(CodexClient.prototype, "request", async (method, params) => {
    if (method === "thread/read") {
      assert.equal(params.includeTurns, false);
      return { thread: { ...main, historyMode: "paginated" } };
    }
    if (method === "thread/turns/list") {
      assert.equal(params.itemsView, "notLoaded");
      if (params.cursor) assert.equal(params.cursor, "opaque-turn");
      const turns = params.cursor ? ["b", "a"] : ["d", "c"];
      return { data: turns.map(id => ({ id, status: "completed", items: [] })), nextCursor: params.cursor ? null : "opaque-turn" };
    }
    assert.equal(method, "thread/items/list");
    const { turnId } = params;
    requested.push(turnId);
    assert.equal(params.deferOutput.commandExecution, true);
    const row = item => ({ turnId, item, startedAtMs: 100005 });
    const user = id => row({ type: "userMessage", id, content: [{ type: "text", text: id }] });
    if (!params.cursor) return { data: [user("first"), row({ type: "commandExecution", id: "cmd", command: "rg sample", aggregatedOutput: "DO_NOT_SEND" })],
      nextCursor: "opaque-item" };
    assert.equal(params.cursor, "opaque-item");
    return { data: [user("steer"), row({ type: "agentMessage", id: "answer", phase: "final_answer", text: "done" })] };
  });
  const page = await get("/api/threads/main?limit=2&view=compact");
  assert.equal(page.nextBefore, "c");
  assert.equal(page.turns[0].processItemCount, 1);
  assert.deepEqual(page.turns[0].items.map(item => item.id), ["first", "steer", "answer"]);
  assert.deepEqual(requested.sort(), ["c", "c", "d", "d"]);
  requested.length = 0;
  const older = await get("/api/threads/main?limit=2&before=c");
  assert.deepEqual(older.turns.map(turn => turn.id), ["a", "b"]);
  assert.equal(older.hasMoreBefore, false);
  assert.deepEqual(requested.sort(), ["a", "a", "b", "b"]);
  assert.doesNotMatch(JSON.stringify(older), /DO_NOT_SEND/);
  requested.length = 0;
  const detail = await get("/api/threads/main/turns/b");
  assert.deepEqual(requested, ["b", "b"]);
  assert.equal(detail.turn.items[1].createdAt, 100.005);
});

test("a broken peer cannot loop a mobile history request indefinitely", async t => {
  t.mock.method(CodexClient.prototype, "request", async method => {
    if (method === "thread/read") return { thread: { ...main, historyMode: "paginated" } };
    return { data: [], nextCursor: "stuck" };
  });
  await assert.rejects(get("/api/threads/main"), /Repeated Codex cursor/);
});

test("ancestor discovery shares parallel reads, follows both archive states and invalidates only the changed branch", async t => {
  let peer;
  let now = Date.now();
  t.mock.method(Date, "now", () => now);
  const parents = ["one", "two"].map(id => ({ ...main, id, historyMode: "paginated" }));
  const calls = [];
  const nested = (id, parentThreadId) => ({ id, parentThreadId, updatedAt: 1, status: { type: "idle" } });
  t.mock.method(CodexClient.prototype, "request", async function (method, params) {
    peer = this;
    if (method === "thread/turns/list") return { data: [{ status: "completed" }] };
    assert.equal(method, "thread/list");
    const { ancestorThreadId: parent, archived } = params;
    if (!parent) return { data: archived ? [] : [...parents, nested("ordinary", "one")] };
    calls.push(parent);
    if (parent === "two") return { data: [] };
    return { data: archived ? [nested("archived", "one")] :
      [nested("nested", "archived"), nested("deep", "ordinary"), nested("foreign", "two")] };
  });
  const [a, b] = await Promise.all([get("/api/projects"), get("/api/projects")]);
  assert.deepEqual(a, b);
  const [one, two] = a.data[0].threads;
  assert.equal(one.subagents[0].subagents[0].id, "nested");
  assert.equal(one.subagents[1].subagents[0].id, "deep", "ordinary children can connect an untitled grandchild");
  assert.deepEqual(two.subagents, [], "a peer ignoring ancestorThreadId must not seed another parent's cache");
  assert.deepEqual(calls.sort(), ["one", "one", "two", "two"]);
  now += 4000;
  await get("/api/projects");
  assert.equal(calls.length, 4);
  parents[0].updatedAt++;
  await get("/api/projects");
  assert.deepEqual(calls.slice(4), ["one", "one"]);
  parents[1].status = { type: "active" };
  await get("/api/projects");
  now += 4000;
  await get("/api/projects");
  assert.deepEqual(calls.slice(6), ["two", "two", "two", "two"]);
  const { mobileHistoryPage } = await import("../src/mobile-history.js");
  const page = { thread: parents[0], turns: [{ id: "turn", items: [{ id: "message" }] }] };
  const { syncToken } = mobileHistoryPage(page);
  assert.equal(mobileHistoryPage(page, syncToken).retained.turn, 1);
  peer.emit("notification", { method: "account/updated", params: {} });
  assert.equal(mobileHistoryPage(page, syncToken).retained, undefined, "account changes expire mobile history cursors");
  await get("/api/projects");
  assert.equal(calls.length, 14);
  peer.emit("disconnected");
});

test("an older peer rejecting ancestorThreadId keeps ordinary children and cannot mix archived roots", async t => {
  let peer, probes = 0;
  t.mock.method(CodexClient.prototype, "request", async function (method, params) {
    peer = this;
    if (method === "thread/turns/list") return { data: [{ status: "failed" }] };
    if (params.ancestorThreadId) {
      probes++;
      throw Object.assign(new Error("unknown field ancestorThreadId"), { error: { code: -32602 } });
    }
    return { data: params.archived ? [{ ...main, id: "archived-parent" }, child("done")] : [{ ...main, historyMode: "paginated" }] };
  });
  for (let i = 0; i < 2; i++) {
    const projects = await get("/api/projects");
    assert.equal(projects.total, 1);
    assert.equal(projects.data[0].threads[0].subagents[0].agentStatus, "failed");
  }
  assert.equal(probes, 1);
  peer.emit("disconnected");
  await get("/api/projects");
  assert.equal(probes, 2);
  peer.emit("disconnected");
});

test("a parent event discovers a new untitled remote child without waiting for a parent revision", async t => {
  let peer, current = null, requests = 0;
  const parent = { ...main, historyMode: "paginated" };
  t.mock.method(CodexClient.prototype, "request", async function (method, params) {
    peer = this;
    if (method === "thread/turns/list") return { data: [{ status: "completed" }] };
    if (!params.ancestorThreadId) return { data: params.archived ? [] : [parent] };
    requests++;
    return { data: !params.archived && current ? [current] : [] };
  });
  const status = async () => (await get("/api/projects")).data[0].threads[0].subagents[0]?.agentStatus;
  const notify = kind => peer.emit("notification", { method: "item/completed", params: {
    threadId: "main", completedAtMs: Date.now(), item: { type: "subAgentActivity", agentThreadId: "new", kind },
  } });
  assert.equal(await status(), undefined);
  current = child("new");
  notify("started");
  assert.equal(await status(), "active");
  current = child("new", { type: "active", activeFlags: ["waitingOnApproval"] });
  notify("completed");
  assert.equal(await status(), "waiting", "direct live status takes precedence over the parent's generic event");
  current = child("new", { type: "systemError" });
  notify("interacted");
  assert.equal(await status(), "failed");
  assert.equal(requests, 8);
  await new Promise(resolve => setTimeout(resolve, 150));
  peer.emit("disconnected");
});
