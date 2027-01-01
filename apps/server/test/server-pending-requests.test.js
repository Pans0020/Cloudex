import test, { after } from "node:test";
import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { Readable } from "node:stream";
import { gunzipSync } from "node:zlib";

const home = await fs.mkdtemp(path.join(os.tmpdir(), "cloudex-pending-"));
after(() => fs.rm(home, { recursive: true, force: true }));
Object.assign(process.env, { AUTH_TOKEN: "fixture", CLOUDEX_AGENT_PROVIDER: "codex",
  CLOUDEX_HISTORY_SOURCE: "api-only", CLOUDEX_STATE_DIR: home, CODEX_HOME: home,
  CODEX_SESSIONS_DIR: path.join(home, "sessions"), CODEX_ARCHIVED_SESSIONS_DIR: path.join(home, "archived_sessions"),
  CODEX_CONTROL_SOCKET: path.join(home, "no-socket"), CODEX_BIN: path.join(home, "no-codex") });
const { config } = await import("../src/config.js");
const { CodexClient } = await import("../src/codex-client.js");
const { handle, errorResponse } = await import("../src/server.js");
const headers = { authorization: "Bearer fixture", "accept-encoding": "gzip" };
const api = route => new URL("http://localhost/api/" + route);

function request(route, payload, afterDispatch) {
  const req = Readable.from(payload ? [JSON.stringify(payload)] : []);
  Object.assign(req, { method: payload ? "POST" : "GET", headers });
  const result = Promise.withResolvers();
  const res = {
    req,
    writeHead(status, headers) { this.status = status; this.compressed = headers["content-encoding"] === "gzip"; },
    end(data) { result.resolve({ status: this.status, ...JSON.parse(this.compressed ? gunzipSync(data) : data) }); },
  };
  handle(req, res, api(route)).then(afterDispatch, error => errorResponse(res, error));
  return result.promise;
}

async function events(during) {
  const chunks = [];
  const stream = Object.assign(new EventEmitter(), { writeHead() {}, write: value => chunks.push(value) });
  try {
    await handle({ method: "GET", headers }, stream, api("events?view=mobile"));
    if (during) { chunks.length = 0; during(); }
    return chunks.join("");
  } finally { stream.emit("close"); }
}

async function openThread(t, path) {
  const stream = Object.assign(new EventEmitter(), {
    chunks: [], destroyed: false, closes: 0,
    writeHead(status) { this.status = status; },
    write(chunk) { this.chunks.push(chunk); },
    end(chunk) { if (chunk) this.chunks.push(chunk); },
    // Deliberately defer close until a replacement with the same lease has opened.
    destroy() { this.destroyed = true; this.closes++; },
  });
  t.after(() => stream.emit("close"));
  await handle({ method: "GET", headers }, stream, api("threads/" + path)).catch(error => errorResponse(stream, error));
  return stream;
}

const delta = (peer, threadId, value) => peer.emit("notification", {
  method: "item/agentMessage/delta", params: { threadId, turnId: "t", itemId: "m", delta: value },
});

async function fixture(t, source = "api-only") {
  let peer;
  const sent = [];
  t.mock.method(CodexClient.prototype, "listModels", async function() { peer = this; return { data: [] }; });
  await request("models");
  config.historySource = source;
  peer.socket = { send: value => sent.push(JSON.parse(value)) };
  t.after(() => {
    peer.socket = null;
    peer.pendingServerRequests.clear();
    peer.emit("disconnected");
    config.historySource = "api-only";
  });
  const emit = message => peer.onMessage(JSON.stringify(message));
  const ask = threadId => {
    emit({ id: 7, method: "item/tool/requestUserInput", params: { threadId, questions: [{ id: "q", question: threadId }] } });
    emit({ id: 8, method: "item/commandExecution/requestApproval", params: { threadId, command: threadId } });
  };
  return { ask, sent, peer, reset: () => emit({ method: "account/updated", params: {} }) };
}

async function replies() {
  const [input] = (await request("inputs")).data;
  const [approval] = (await request("approvals")).data;
  return () => Promise.all([
    request("inputs/7/respond", { requestKey: input.requestKey, answers: { q: { answers: ["yes"] } } }),
    request("approvals/8/respond", { requestKey: approval.requestKey, decision: "decline" }),
  ]).then(rows => rows.map(row => row.status));
}

test("remote account changes retire pending prompts, including replies still uploading and replay on a new stream", async t => {
  const { ask, sent, peer, reset } = await fixture(t);
  ask("old-account");
  const reply = await replies();
  let uploading;
  const retired = await events(() => { uploading = reply(); reset(); });
  assert.deepEqual(await uploading, [409, 409]);
  assert.match(retired, /event: input\/resolved/);
  assert.match(retired, /event: approval\/resolved/);
  assert.doesNotMatch(retired, /old-account/);
  assert.deepEqual((await request("inputs")).data, []);
  assert.deepEqual((await request("approvals")).data, []);
  assert.equal(peer.pendingServerRequests.size, 0);
  assert.doesNotMatch(await events(), /old-account|input\/requested|approval\/requested/);
  ask("new-account");
  assert.deepEqual(await reply(), [409, 409]);
  assert.deepEqual(sent, []);
  const fresh = await replies();
  assert.deepEqual(await fresh(), [200, 200]);
});

test("a compressed pending list cannot finish writing a retired remote account", async t => {
  const { ask, reset } = await fixture(t);
  ask("old-account".repeat(300));
  const uploading = Promise.all([request("inputs"), request("approvals")]);
  reset();
  assert.deepEqual((await uploading).map(row => row.status), [409, 409]);
});

test("scope is checked again when a large directory finishes compressing, without retiring on ready", async t => {
  const { peer, reset } = await fixture(t);
  t.mock.method(peer, "request", async (method, params) => {
    assert.equal(method, "thread/list");
    return { data: params.archived ? [] : [{ id: "main", cwd: "/example", preview: "project".repeat(500) }] };
  });
  assert.equal((await request("projects", undefined, () => peer.emit("ready"))).status, 200);
  assert.equal((await request("projects", undefined, reset)).status, 409);
});

test("disconnect does not echo a retired remote command or transfer pending prompts", async t => {
  const { ask, peer } = await fixture(t);
  ask("retired-command");
  const retired = await events(() => peer.emit("disconnected"));
  assert.match(retired, /event: approval\/resolved/);
  assert.doesNotMatch(retired, /retired-command/);
  assert.deepEqual((await request("inputs")).data, []);
  assert.deepEqual((await request("approvals")).data, []);
});

test("an archived directory is also rechecked after compression", async t => {
  const { peer, reset } = await fixture(t);
  t.mock.method(peer, "request", async method => {
    assert.equal(method, "thread/list");
    return { data: [{ id: "archived", cwd: "/example", preview: "retired".repeat(500) }] };
  });
  const old = await request("threads?archived=true", undefined, reset);
  assert.equal(old.status, 409);
  assert.equal(old.data, undefined);
});

test("read markers stay account-bound even for compressed local history responses", async t => {
  const { peer, reset } = await fixture(t, "cli-local");
  const id = "11000000-0000-4000-8000-000000000003";
  const row = { id, cwd: "/example", thread_source: "user" };
  const sessions = process.env.CODEX_SESSIONS_DIR;
  await fs.mkdir(sessions, { recursive: true });
  await fs.writeFile(path.join(sessions, "rollout-2026-12-31-" + id + ".jsonl"),
    JSON.stringify({ timestamp: new Date().toISOString(), type: "session_meta", payload: row }) + "\n");
  const state = { revision: "r".repeat(2048), firstUnread: null };
  t.mock.method(peer, "request", async method => {
    assert.equal(method, "thread/list");
    return { data: [row], readStates: { [id]: state } };
  });
  assert.deepEqual((await request("read-states")).data, { [id]: state });
  assert.equal((await request("read-states", undefined, reset)).status, 409);
});

test("local prompts remain answerable across an account notification on the same control socket", async t => {
  const { ask, sent, reset } = await fixture(t, "cli-local");
  ask("local".repeat(500));
  const original = replies();
  reset();
  const reply = await original;
  const uploading = reply();
  reset();
  assert.deepEqual(await uploading, [200, 200]);
  assert.deepEqual(sent.map(row => row.id), [7, 8]);
});

for (const reason of ["account change", "disconnect"]) {
  test(reason + " retires old thread streams and leases without detaching replacements or global events", async t => {
    const { peer, reset } = await fixture(t);
    t.mock.timers.enable({ apis: ["setTimeout", "setInterval"] });
    const unsubscribe = t.mock.method(peer, "unsubscribeThread", async () => {});
    const lease = "leaseId=378423e6-a731-48ba-aeba-6e759a029011";
    const path = "shared/stream?view=mobile&lease=1&" + lease;
    (await openThread(t, "shared/stream")).emit("close");
    t.mock.timers.tick(250);
    // CodexClient may still be awaiting an earlier subscription before release.
    const shouldRelease = unsubscribe.mock.calls[0].arguments[1];
    assert.equal(shouldRelease(), true);
    unsubscribe.mock.resetCalls();
    (await openThread(t, "shared/stream")).emit("close"); // Pending release from the retiring directory.
    const old = await openThread(t, path);
    const passive = await openThread(t, "shared/stream");
    const legacy = await openThread(t, "other/stream?lease=1");
    delta(peer, "shared", "previous-event");
    assert.match(old.chunks.join(""), /previous-event/);
    const global = await events(() => {
      if (reason === "disconnect") peer.emit("disconnected");
      else reset();
      peer.emit("ready");
    });
    assert.equal(global.match(/event: readStates\/changed/g)?.length, 2);
    delta(peer, "shared", "next-account-event");
    delta(peer, "other", "next-account-event");
    for (const stream of [old, passive, legacy]) {
      assert.doesNotMatch(stream.chunks.join(""), /next-account-event/);
      assert.equal(stream.closes, 1);
      assert.equal(stream.cloudexLease, undefined);
    }
    const next = await openThread(t, path);
    assert.doesNotMatch(next.chunks.join(""), /previous-event/);
    assert.equal(shouldRelease(), false);
    old.emit("close");
    passive.emit("close");
    t.mock.timers.tick(15_000);
    assert.equal((await request("threads/shared/lease?" + lease, {})).status, 200);
    t.mock.timers.tick(6_000);
    for (const stream of [old, passive, legacy]) {
      assert.doesNotMatch(stream.chunks.join(""), /keep-alive/);
      assert.equal(stream.closes, 1);
    }
    delta(peer, "shared", "live-after-old-close");
    assert.match(next.chunks.join(""), /live-after-old-close/);
    assert.equal(unsubscribe.mock.callCount(), 0);
    t.mock.timers.tick(15_000);
    assert.equal(next.closes, 1);
    t.mock.timers.tick(250);
    assert.equal(unsubscribe.mock.callCount(), 1);
  });

  test(reason + " while opening a stream rejects it before ready and replay", async t => {
    const { peer, reset } = await fixture(t);
    const opening = openThread(t, "opening/stream?view=mobile");
    if (reason === "disconnect") peer.emit("disconnected");
    else reset();
    delta(peer, "opening", "new-account-event");
    const stream = await opening;
    assert.equal(stream.status, 409);
    assert.doesNotMatch(stream.chunks.join(""), /event: ready|replay|new-account-event/);
  });
}

test("local CLI history keeps its thread streams across account and control changes", async t => {
  const { peer, reset } = await fixture(t, "cli-local");
  const stream = await openThread(t, "local/stream?view=mobile&lease=1");
  reset();
  peer.emit("disconnected");
  delta(peer, "local", "local-event");
  assert.equal(stream.closes, 0);
  assert.match(stream.chunks.join(""), /local-event/);
});
