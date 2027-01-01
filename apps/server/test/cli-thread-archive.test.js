import test, { after, beforeEach } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { Readable } from "node:stream";

const home = await fs.mkdtemp(path.join(os.tmpdir(), "cloudex-cli-archive-"));
after(() => fs.rm(home, { recursive: true, force: true }));
Object.assign(process.env, {
  HOME: home, USERPROFILE: home, AUTH_TOKEN: "archive-only", CODEX_HOME: home, CLOUDEX_STATE_DIR: home,
  CODEX_SESSIONS_DIR: path.join(home, "sessions"), CODEX_ARCHIVED_SESSIONS_DIR: path.join(home, "archived"),
  QWEN_SESSIONS_DIR: path.join(home, "qwen"), CLAUDE_SESSIONS_DIR: path.join(home, "claude"),
  CLOUDEX_AGENT_PROVIDER: "qwen-claude", CLAUDE_GATEWAY_MODEL_DISCOVERY: "0",
});
const { config } = await import("../src/config.js");
const { CodexClient } = await import("../src/codex-client.js");
const { handle, errorResponse } = await import("../src/server.js");
const scope = { archiveScope: "cloudex" };
const file = name => path.join(home, name + "-threads.json");
const stored = async name => JSON.parse(await fs.readFile(file(name), "utf8"));
const row = (id, extra) => ({ id, cwd: "/example", archived: true, turns: [], updatedAt: 10, ...extra });
const providers = ["claude", "qwen"];
const sharedID = "0195ff83-9555-7882-b490-824c7db65004";
const source = JSON.stringify({ type: "user", cwd: "/example", message: { parts: [{ text: "source" }], content: "source" } });
const remote = name => path.join(home, name, "project", ...(name === "qwen" ? ["chats"] : []), name + ".jsonl");
for (const provider of providers) {
  const threads = [row("collision"), row("child-" + provider, { parentThreadId: "parent-" + provider }),
    row("readonly", { canAcceptDirectInput: false }), row("active", { status: { type: "active" } }),
    row("wrong", { provider: "codex" }), row("unmarked", { archived: "yes" }), row("protected"), row("retry"),
    row("invalid/id"), row("stale"), row("first"), row("second"),
    row("running-" + provider, { archived: false, status: { type: "active" } }),
    { id: "legacy-" + provider, archived: true, turns: [] }];
  if (provider === "qwen") threads.push(row(sharedID));
  await fs.writeFile(file(provider), JSON.stringify({ version: 1, threads }));
  await fs.mkdir(path.dirname(remote(provider)), { recursive: true });
  await fs.writeFile(remote(provider), source);
}

beforeEach(t => {
  config.providers = providers;
  config.historySource = "cli-local";
  const rpc = t.mock.method(CodexClient.prototype, "request", async () => { throw new Error("Unexpected Codex request"); });
  t.after(() => assert.equal(rpc.mock.callCount(), 0));
});

async function request(route, body, status = 200, auth = true) {
  const req = Readable.from(body ? [JSON.stringify(body)] : []);
  req.method = body ? "POST" : "GET";
  req.headers = auth ? { authorization: "Bearer archive-only" } : {};
  const res = {
    writeHead(code) { this.code = code; },
    end(data) { this.data = JSON.parse(data); },
  };
  await handle(req, res, new URL("http://localhost/api/" + route)).catch(error => errorResponse(res, error));
  assert.equal(res.code, status, JSON.stringify(res.data));
  return res.data;
}

test("CLI archive round trips preserve the provider transcript and paused queue", async () => {
  const health = await request("health");
  assert.equal(health.cliThreadUnarchive, true);
  assert.equal(health.threadUnarchive, false);
  for (const provider of providers) {
    config.historySource = provider === "qwen" ? "api-only" : "cli-local";
    const route = "threads/" + provider;
    const action = { ...scope, provider };
    await request(route + "/archive", { archiveScope: "codex" }, 409);
    await request(route + "/archive", provider === "claude" ? {} : action);
    assert.ok(!(await request("threads")).data.some(t => t.id === provider));
    const archived = (await request("threads?archived=true")).data.find(t => t.id === provider);
    assert.equal(archived.archiveScope, "cloudex");
    assert.equal(archived.provider, provider);
    await request(route + "/queue", { action: "resume" }, 409);
    assert.equal((await request(route + "/queue")).paused, true);
    const before = await stored(provider);
    const other = providers.find(name => name !== provider);
    const unrelated = await stored(other);
    const restore = route + "/unarchive";
    await request(restore, action, 401, false);
    await request(restore, { archiveScope: "codex" }, 409);
    await request(restore, { ...scope, provider: other }, 409);
    assert.deepEqual(await request(restore, provider === "claude" ? scope : action), { threadId: provider, archived: false });
    await request(restore, scope, 409);
    before.threads.find(t => t.id === provider).archived = false;
    assert.deepEqual(await stored(provider), before);
    assert.deepEqual(await stored(other), unrelated);
    assert.equal(await fs.readFile(remote(provider), "utf8"), source);
    assert.ok((await request("threads")).data.some(t => t.id === provider && !t.archiveScope));
    assert.equal((await request(route + "/queue")).paused, true);
  }
  await assert.rejects(fs.access(path.join(home, "archived-cli-threads.json")), { code: "ENOENT" });
});

test("CLI restore rejects invalid, ambiguous, disabled and read-only sessions", async () => {
  await request("threads/collision/unarchive", scope, 409);
  await request("threads/collision/queue", undefined, 409);
  assert.ok(!(await request("threads?archived=true")).data.some(t => t.id === "collision" && t.archiveScope));
  await request("threads/unknown/unarchive", scope, 404);
  await request("threads/bad%2Fid/unarchive", scope, 422);
  for (const provider of providers) {
    config.providers = [provider];
    const before = await stored(provider);
    const rows = (await request("threads?archived=true")).data;
    assert.ok(!rows.some(t => t.id === "invalid/id" && t.archiveScope));
    // Keep child authorization checks separate from cross-provider ID collisions.
    const child = "child-" + provider;
    for (const id of [child, "active", "readonly", "unmarked", "wrong"]) {
      assert.ok(!rows.some(t => t.id === id && t.archiveScope));
      await request("threads/" + id + "/unarchive", scope, 409);
    }
    await request(`threads/${child}/archive`, scope, 403);
    assert.equal((await request(`threads/${child}/queue`)).paused, false);
    await request("threads/protected/unarchive", {}, 422);
    await request("threads/protected/unarchive", { ...scope, provider: providers.find(p => p !== provider) }, 409);
    assert.deepEqual(await stored(provider), before);
  }
});

test("CLI restore rechecks the persisted marker and serializes concurrent changes", async () => {
  config.providers = ["qwen"];
  assert.ok((await request("threads?archived=true")).data.some(t => t.id === "stale" && t.archiveScope));
  const saved = await stored("qwen");
  saved.threads.find(t => t.id === "stale").archived = false;
  await fs.writeFile(file("qwen"), JSON.stringify(saved));
  await request("threads/stale/unarchive", scope, 409);
  await Promise.all(["first", "second"].map(id => request("threads/" + id + "/unarchive", scope)));
  for (const id of ["first", "second"]) saved.threads.find(t => t.id === id).archived = false;
  assert.deepEqual(await stored("qwen"), saved);
});

test("CLI restore leaves the archive available for retry after a failed write", async t => {
  config.providers = ["qwen"];
  const before = await stored("qwen");
  const rename = t.mock.method(fs, "rename", async () => { throw new Error("disk unavailable"); });
  await request("threads/retry/unarchive", scope, 500);
  rename.mock.restore();
  assert.deepEqual(await stored("qwen"), before);
  await request("threads/retry/unarchive", scope);
  assert.equal((await stored("qwen")).threads.find(t => t.id === "retry").archived, false);
});

test("running CLI roots remain controllable and old local archives restore without provider metadata", async () => {
  for (const provider of providers) {
    config.providers = [provider];
    const id = "running-" + provider;
    const running = (await request("threads")).data.find(t => t.id === id);
    assert.equal(running.canAcceptDirectInput, true);
    assert.equal(running.status.type, "active");
    assert.equal((await request("threads/" + id)).thread.canAcceptDirectInput, true);
    for (const body of [{}, scope]) await request("threads/" + id + "/archive", body, 409);
    assert.equal((await request("threads/" + id + "/queue")).paused, false);
    const legacy = "legacy-" + provider;
    assert.equal((await request("threads?archived=true")).data.find(t => t.id === legacy).archiveScope, "cloudex");
    await request("threads/" + legacy + "/unarchive", scope);
    assert.deepEqual((await stored(provider)).threads.find(t => t.id === legacy), { id: legacy, archived: false, turns: [] });
    assert.ok((await request("threads")).data.some(t => t.id === legacy));
  }
});

test("a newly discovered Codex owner prevents a cached CLI restore", async () => {
  config.providers = ["codex", ...providers];
  assert.ok((await request("threads?archived=true")).data.some(t => t.id === sharedID && t.archiveScope));
  const before = await stored("qwen");
  await fs.mkdir(config.codexSessionsDir, { recursive: true });
  await fs.writeFile(path.join(config.codexSessionsDir, "rollout-2026-10-03-" + sharedID + ".jsonl"),
    JSON.stringify({ type: "session_meta", payload: { id: sharedID, cwd: "/example" } }) + "\n");
  await request("threads/" + sharedID + "/unarchive", { ...scope, provider: "qwen" }, 409);
  assert.deepEqual(await stored("qwen"), before);
});
