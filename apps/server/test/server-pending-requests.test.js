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
