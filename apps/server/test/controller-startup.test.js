import assert from "node:assert/strict";
import { once } from "node:events";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test, { after } from "node:test";

const home = await fs.mkdtemp(path.join(os.tmpdir(), "cloudex-startup-"));
const sessions = path.join(home, "sessions");
after(() => fs.rm(home, { recursive: true, force: true }));
Object.assign(process.env, {
  HOST: "127.0.0.1", PORT: "0", AUTH_TOKEN: "fixture-only", CLOUDEX_AGENT_PROVIDER: "codex",
  CLOUDEX_STATE_DIR: home, CODEX_BIN: process.execPath, CODEX_HOME: home, CODEX_SESSIONS_DIR: sessions,
});
const { config } = await import("../src/config.js");
const { CodexClient, CodexError } = await import("../src/codex-client.js");
const { startServer } = await import("../src/server.js");

test("an API-only controller still requires a working control connection", async t => {
  config.historySource = "api-only";
  t.mock.method(CodexClient.prototype, "connectWithRetry", async () => { throw new CodexError("offline"); });
  await assert.rejects(startServer(), /offline/);
});

async function localController(t) {
  config.historySource = "cli-local";
  t.mock.method(console, "log", () => {});
  const server = await startServer();
  t.after(() => new Promise(resolve => server.close(resolve)));
  if (!server.listening) await once(server, "listening");
  const api = "http://127.0.0.1:" + server.address().port + "/api/";
  return (route, body, token = "fixture-only") => fetch(api + route, {
    method: body ? "POST" : "GET", headers: token ? { authorization: "Bearer " + token } : {},
    body: body && JSON.stringify(body), signal: t.signal,
  });
}

const localProxy = { skip: process.platform === "win32", timeout: 10_000 };
test("a failed handshake leaves local history online and never consumes a write ID", localProxy, async t => {
  t.mock.method(console, "warn", () => {});
  t.mock.method(CodexClient.prototype, "connectWithRetry", async () => { throw new CodexError("offline"); });
  const request = await localController(t);
  assert.equal((await request("projects")).status, 200);
  for (let i = 0; i < 2; i++) {
    const failed = await request("threads", { noProject: true, clientUserMessageId: "not-dispatched" });
    assert.equal(failed.status, 502);
    assert.equal((await failed.json()).sendUnconfirmed, false);
  }
});

test("authenticated local reads work during initialization and RPCs wait for it", localProxy, async t => {
  const id = "10000000-0000-4000-8000-000000000001";
  await fs.mkdir(sessions, { recursive: true });
  const rows = [
    { type: "session_meta", payload: { id, cwd: "/example", source: "cli", name: "Local history" } },
    { type: "event_msg", payload: { type: "task_started", turn_id: "t" } },
    { type: "event_msg", payload: { type: "user_message", message: "Visible while connecting" } },
    { type: "event_msg", payload: { type: "task_complete", turn_id: "t" } },
  ];
  await fs.writeFile(path.join(sessions, "rollout-2026-12-31-" + id + ".jsonl"),
    rows.map(row => JSON.stringify({ ...row, timestamp: new Date().toISOString() }) + "\n").join(""));
  const sent = [];
  let client;
  t.mock.method(CodexClient.prototype, "connectProxy", async function () {
    client = this;
    this.socket = { closed: false, close() {}, send(raw) {
      const rpc = JSON.parse(raw);
      sent.push(rpc);
      if (rpc.method === "thread/start") client.onMessage(JSON.stringify({ id: rpc.id, result: { thread: { id: "created" } } }));
    } };
  });
  const request = await localController(t);
  t.after(() => client.stop());
  const dispatched = Promise.withResolvers();
  t.mock.method(client, "request", (method, params) => {
    if (method === "thread/start") dispatched.resolve();
    return CodexClient.prototype.request.call(client, method, params);
  });
  assert.equal((await request("projects", undefined, null)).status, 401);
  assert.equal((await (await request("health")).json()).codexConnected, false);
  const create = request("threads", { noProject: true, clientUserMessageId: "created-once" });
  await dispatched.promise;
  const projects = await (await request("projects")).json();
  assert.equal(projects.data[0].threads[0].id, id);
  const detail = await (await request("threads/" + id)).json();
  assert.equal(detail.turns[0].items[0].content[0].text, "Visible while connecting");
  assert.deepEqual(sent.map(rpc => rpc.method), ["initialize"]);
  client.onMessage(JSON.stringify({ id: sent[0].id, result: {} }));
  assert.equal((await create).status, 201);
  assert.deepEqual(sent.map(rpc => rpc.method), ["initialize", "initialized", "thread/start"]);
  assert.equal((await (await request("health")).json()).codexConnected, true);
});
