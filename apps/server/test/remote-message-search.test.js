import test, { after } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";

const home = await fs.mkdtemp(path.join(os.tmpdir(), "cloudex-remote-search-"));
after(() => fs.rm(home, { recursive: true, force: true }));
Object.assign(process.env, { CODEX_HOME: home, CODEX_SESSIONS_DIR: path.join(home, "sessions"),
  CLOUDEX_STATE_DIR: home, CLOUDEX_HISTORY_SOURCE: "api-only", CLOUDEX_AGENT_PROVIDER: "codex",
  AUTH_TOKEN: "fixture", CODEX_BIN: "/nonexistent-codex" });
const { CodexClient } = await import("../src/codex-client.js");
const { handle } = await import("../src/server.js");

async function read(route, q, res = {}) {
  const url = new URL("http://localhost/api/" + route);
  if (q != null) url.searchParams.set("q", q);
  let json;
  res.writeHead = status => assert.equal(status, 200);
  res.end = data => { json = JSON.parse(data); };
  await handle({ method: "GET", headers: { authorization: "Bearer fixture" } }, res, url);
  return json;
}
const directory = (id, term) => read("threads/" + id + "/message-index", term);
const user = (id, text) => ({ type: "userMessage", id, content: [{ type: "text", text }] });
const answer = (id, text) => ({ type: "agentMessage", id, text, phase: "final_answer" });
const turn = (id, ...items) => ({ id, status: "completed", startedAt: 10, items });
const thread = (id, turns, extra) => ({ id, cwd: "/example", historyMode: "paginated", turns, ...extra });
const hit = (turnId, itemId) => ({ turnId, itemId, turnCursor: "turn:" + turnId, snippet: "PRIVATE INDEX TEXT" });
function page(rows, { cursor, limit }) {
  const offset = Number(cursor);
  return { data: rows.slice(offset, offset + limit), nextCursor: offset + limit < rows.length ? String(offset + limit) : null };
}

// Exercise the HTTP handlers with an isolated in-memory transport. Codex 0.180
// summary rows can omit plans and earlier steers even on a matching turn.
function fixture(t, threads, override) {
  const calls = [];
  t.mock.method(CodexClient.prototype, "request", async function(method, params) {
    calls.push({ method, ...params });
    const custom = await override?.(method, params, this);
    if (custom) return custom;
    if (method === "thread/list") return { data: params.archived || params.ancestorThreadId ? []
      : threads.map(row => ({ ...row, turns: [] })) };
    const row = threads.find(t => t.id === params.threadId);
    if (method === "thread/read") return { thread: { ...row, turns: params.includeTurns ? row.turns : [] } };
    if (method === "thread/turns/list") {
      const headers = row.turns.toReversed().map(({ items, ...header }) => ({ ...header,
        items: params.itemsView === "summary" ? items.filter(i => i.type !== "plan" && i.id !== "steer") : [] }));
      return page(headers, params);
    }
    if (method === "thread/items/list") {
      const items = row.turns.find(t => t.id === params.turnId).items;
      return page(items.map(item => ({ turnId: params.turnId, item, startedAtMs: 12500 })), params);
    }
    throw new Error("Unexpected RPC " + method);
  });
  return method => calls.filter(c => c.method === method);
}

test("sparse remote hits hydrate each candidate once and recheck full text in turn order", async t => {
  const rows = Array.from({ length: 203 }, (_, i) => turn("t" + i, user("q" + i, "Question"), answer("a" + i, "Answer")));
  const steer = user("steer", "先看\n\t地图，再看地图");
  rows[2].items.splice(1, 0, steer, steer);
  rows[120].items.unshift({ ...answer("comment", "先看 地图 PRIVATE"), phase: "commentary" });
  rows[200].items[1].text = "🙂".repeat(550) + "先看   地图" + "尾".repeat(600);
  const hits = [hit("t200", "a200"), hit("t2", "steer"), hit("t2", "steer"), hit("t120", "comment")];
  const calls = fixture(t, [thread("sparse", rows)], (method, params) => {
    if (method === "thread/searchOccurrences") return page(hits, { ...params, limit: 2 });
  });
  const query = " 先看\n  地图 ";
  const result = await directory("sparse", query);
  assert.equal(result.query, query);
  assert.deepEqual(result.data.map(i => i.id), ["q2", "steer", "a2", "q200", "a200"]);
  assert.equal(result.data[1].createdAt, 12.5);
  assert.match(result.data.at(-1).text, /先看 地图/);
  assert.ok(result.data.at(-1).text.length < 240 && result.data.at(-1).text.isWellFormed());
  assert.doesNotMatch(JSON.stringify(result), /PRIVATE/);
  assert.deepEqual(calls("thread/searchOccurrences").map(c => [c.searchTerm, c.cursor]), [["先看", null], ["先看", "2"]]);
  assert.deepEqual(calls("thread/turns/list").map(c => c.itemsView), ["summary", "summary", "summary"]);
  assert.deepEqual(calls("thread/items/list").map(c => c.turnId), ["t2", "t120", "t200"]);
  assert.equal(calls("thread/read").length, 1);
});

test("global search includes inherited answers and omitted plans but excludes hidden and unrelated rows", async t => {
  const before = turn("before", user("same", "查原文"), answer("answer", "原文说明"));
  const other = turn("other", answer("other-answer", "无"));
  const root = thread("source", [before, other, turn("later", user("same", "原文问题"), answer("out", "无"))]);
  const branch = thread("fork", [before, other, turn("own", user("same", "修订"), { type: "plan", id: "plan", text: "原文规划" })],
    { forkedFromId: root.id });
  const masked = thread("masked", [other, turn("hidden", user("q", "无"), {
    ...answer("no", "PRIVATE 原文"), moderation: { display: { mode: "hide" } },
  })]);
  const empty = thread("no-match", [turn("other", user("x", "无"), answer("y", "无"))]);
  const internal = thread("review", [before], { threadSource: "guardian_review" });
  const calls = fixture(t, [root, branch, masked, empty, internal], (method, { threadId }, peer) => {
    if (method === "thread/searchOccurrences") {
      if (threadId === masked.id) peer.emit("notification", { method: "item/removed",
        params: { threadId: root.id, turnId: before.id, itemId: "same" } });
      return { data: ({ source: [hit("before", "same"), hit("later", "same")],
        fork: [hit("before", "answer")], masked: [hit("hidden", "no")] })[threadId] || [] };
    }
  });
  const result = await read("search/messages", "原文");
  assert.deepEqual(result.data.map(hit => [hit.threadId, hit.turnId, hit.messageId]), [
    ["source", "before", "answer"], ["source", "later", "same"], ["fork", "before", "answer"], ["fork", "own", "plan"],
  ]);
  assert.doesNotMatch(JSON.stringify(result), /PRIVATE/);
  assert.equal(calls("thread/search").length, 0);
  assert.equal(calls("thread/searchOccurrences").length, 4);
  assert.equal(calls("thread/items/list").filter(c => c.threadId === "no-match").length, 0);
  assert.deepEqual((await directory("fork", "查原文")).data, []);
});

test("a grandparent withdrawal applies before the intermediate fork is opened", async t => {
  const inherited = turn("old", user("q", "Earlier question"), answer("shared", "withdrawn answer"));
  const root = thread("ancestor", [inherited]);
  const middle = thread("intermediate", [inherited], { forkedFromId: root.id });
  const child = thread("grandchild", [inherited, turn("new", answer("shared", "retained answer"))],
    { forkedFromId: middle.id });
  let peer;
  const calls = fixture(t, [child, middle, root], (method, params, client) => {
    peer = client;
    if (method === "thread/searchOccurrences") return { data: [hit("old", "shared")] };
  });
  await read("threads");
  assert.equal(calls("thread/read").length, 0);
  peer.emit("notification", { method: "item/removed",
    params: { threadId: root.id, turnId: inherited.id, itemId: "shared" } });
  assert.deepEqual((await directory(child.id, "withdrawn")).data, []);
  assert.deepEqual((await read("search/messages", "withdrawn")).data, []);
  assert.deepEqual((await directory(child.id, "retained")).data.map(i => i.turnId), ["new"]);
});

test("a missing, stale, malformed, or partial occurrence page falls back without returning partial results", async t => {
  const rows = [turn("a", user("qa", "here"), answer("aa", "one")), turn("b", user("qb", "two"), answer("ab", "here")),
    ...Array.from({ length: 4 }, (_, i) => turn("other" + i, answer("aa", "unrelated")))];
  let mode;
  const calls = fixture(t, [thread("fallback", rows)], (method, params) => {
    if (method === "thread/turns/list" && mode === "summary" && params.itemsView === "summary") {
      throw Object.assign(new Error("old peer"), { code: -32602 });
    }
    if (method !== "thread/searchOccurrences") return;
    if (mode === "unsupported") throw Object.assign(new Error("unsupported"), { error: { code: -32601 } });
    if (mode === "stale") return { data: [hit("gone", "aa")] };
    if (mode === "malformed") return { data: [{ turnId: "a" }] };
    if (mode === "partial" && params.cursor) return { data: null };
    if (mode === "cursor") return { data: [hit("a", "qa")], nextCursor: 12 };
    return { data: [hit("a", "qa")], nextCursor: "same" };
  });
  const modes = ["unsupported", "stale", "malformed", "partial", "cycle", "cursor", "summary"];
  for (mode of modes) {
    assert.deepEqual((await directory("fallback", "here")).data.map(i => i.id), ["qa", "aa", "qb", "ab"], mode);
  }
  assert.equal(calls("thread/items/list").length, modes.length * rows.length);
  assert.equal(calls("thread/turns/list").filter(c => c.itemsView === "notLoaded").length, modes.length);
});

test("denied or disconnected searches never fall back to reading thread bodies", async t => {
  let failure;
  const calls = fixture(t, [thread("denied", [turn("t", answer("a", "other"))])], method => {
    if (method === "thread/searchOccurrences") throw failure;
  });
  for (const reason of [{ status: 403 }, { code: "ECONNRESET" }, { code: "CODEX_REQUEST_TIMEOUT" }, {}]) {
    failure = Object.assign(new Error("read failed"), reason);
    await assert.rejects(directory("denied", "restricted"), error => error === failure);
  }
  assert.equal(calls("thread/items/list").length, 0);
  assert.ok(calls("thread/turns/list").every(c => c.itemsView === "summary"));
});

test("both native thread reads reject a different conversation before exposing its contents", async t => {
  const foreign = thread("different", [turn("foreign", answer("a", "PRIVATE"))]);
  const calls = fixture(t, [thread("legacy-id", [], { historyMode: "legacy" })], (method, params) => {
    if (method === "thread/read" && (params.threadId === "initial" || params.includeTurns)) return { thread: foreign };
  });
  await assert.rejects(directory("initial", "PRIVATE"), { status: 409 });
  await assert.rejects(directory("legacy-id", "PRIVATE"), { status: 409 });
  assert.deepEqual(calls("thread/read").map(c => [c.threadId, c.includeTurns]), [
    ["initial", false], ["legacy-id", false], ["legacy-id", true],
  ]);
  assert.equal(calls("thread/turns/list").length, 0);
  assert.equal(calls("thread/items/list").length, 0);
});

test("a closed directory stops summary paging, fallback and item workers, including unfiltered reads", async t => {
  const rows = Array.from({ length: 103 }, (_, i) => turn("t" + i, user("q", "input"), answer("a", "other")));
  let cancelAt, response;
  const calls = fixture(t, [thread("closed", rows), thread("old", rows, { historyMode: "legacy" })], (method, params) => {
    if (method !== cancelAt) return;
    response.destroyed = true;
    if (method === "thread/searchOccurrences") throw Object.assign(new Error("unsupported"), { error: { code: -32601 } });
    if (method === "thread/items/list") return { data: [{ turnId: params.turnId, item: user("q", "input") }], nextCursor: "more" };
  });
  for (cancelAt of ["thread/turns/list", "thread/searchOccurrences", "thread/items/list", "thread/read"]) {
    const before = calls(cancelAt).length;
    response = { destroyed: false };
    const id = cancelAt === "thread/read" ? "old" : "closed";
    const q = cancelAt === "thread/items/list" ? undefined : "absent";
    assert.equal(await read("threads/" + id + "/message-index", q, response), undefined);
    assert.equal(response.destroyed, true);
    assert.equal(calls(cancelAt).length - before, 1, cancelAt);
  }
  assert.equal(calls("thread/items/list").length, 1);
  assert.ok(!calls("thread/read").some(c => c.includeTurns));
});

test("account changes and API disconnects stop both global workers before the next page or fallback", async t => {
  const threads = Array.from({ length: 8 }, (_, i) => thread("remote-" + i, [turn("t", answer("a", "other"))]));
  let disconnect;
  const calls = fixture(t, threads, (method, params, client) => {
    if (method !== "thread/searchOccurrences") return;
    if (disconnect) client.emit("disconnected");
    else client.emit("notification", { method: "account/updated", params: {} });
    throw Object.assign(new Error("unsupported"), { error: { code: -32601 } });
  });
  for (disconnect of [false, true]) {
    const before = calls("thread/read").length;
    await assert.rejects(read("search/messages", "absent"), { status: 409 });
    assert.ok(calls("thread/read").length - before <= 2);
  }
  assert.equal(calls("thread/items/list").length, 0);
  assert.ok(calls("thread/turns/list").every(c => c.itemsView === "summary"));
});

test("a closed global search never dispatches later conversations", async t => {
  const threads = Array.from({ length: 9 }, (_, i) => thread("queued-" + i, [turn("t", answer("a", "other"))]));
  const response = {};
  const calls = fixture(t, threads, method => {
    if (method === "thread/read") response.destroyed = true;
  });
  assert.equal(await read("search/messages", "absent", response), undefined);
  assert.equal(calls("thread/read").length, 1);
  assert.equal(calls("thread/turns/list").length, 0);
});

test("disconnect while the shared directory is loading invalidates the pending search", async t => {
  const calls = fixture(t, [], (method, params, client) => {
    if (method === "thread/list" && !params.archived) {
      client.emit("disconnected");
      throw new Error("transport closed");
    }
  });
  await assert.rejects(read("search/messages", "absent"), { status: 409 });
  assert.equal(calls("thread/read").length, 0);
});

test("legacy and unfiltered reads bypass search, repeated Unicode occurrences cannot change local matching", async t => {
  const rows = [turn("unicode", user("u", "Straße"), answer("a", "日本語を読みます"))];
  const calls = fixture(t, [thread("legacy", rows, { historyMode: "legacy" }), thread("unicode", rows)], method => {
    if (method === "thread/searchOccurrences") return { data: [hit("unicode", "u"), hit("unicode", "u")] };
  });
  assert.equal((await directory("legacy", "Straße")).data.length, 2);
  assert.equal((await directory("unicode")).query, undefined);
  assert.equal((await directory("unicode", "   ")).data.length, 2);
  assert.equal(calls("thread/searchOccurrences").length, 0);
  assert.deepEqual((await directory("unicode", "ss")).data, []);
  assert.deepEqual((await directory("unicode", "読")).data.map(i => i.id), ["u", "a"]);
  assert.equal(calls("thread/searchOccurrences").length, 1);
});

test("global limit applies to distinct validated messages, not raw occurrences or directory entries", async t => {
  const items = Array.from({ length: 504 }, (_, i) => user("u" + i, "target " + i));
  const hits = items.flatMap(item => [hit("bulk", item.id), hit("bulk", item.id)]);
  const calls = fixture(t, [thread("large", [turn("bulk", ...items), turn("other", answer("no", "different"))])], (method, params) => {
    if (method === "thread/searchOccurrences") return page(hits, params);
  });
  const results = (await read("search/messages", "target")).data;
  assert.equal(results.length, 500);
  assert.equal(results.at(-1).messageId, "u499");
  assert.equal(calls("thread/items/list").length, 7);
  assert.equal(calls("thread/searchOccurrences").length, 1);
  assert.equal((await directory("large", "target")).data.length, 504);
});
