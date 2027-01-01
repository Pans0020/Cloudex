import test, { after } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { PassThrough, Readable } from "node:stream";
import { fileURLToPath } from "node:url";

const root = await fs.mkdtemp(path.join(os.tmpdir(), "cloudex-provider-"));
after(() => fs.rm(root, { recursive: true, force: true }));
Object.assign(process.env, {
  HOME: root, USERPROFILE: root, CODEX_HOME: path.join(root, "codex-home"),
  CODEX_SESSIONS_DIR: path.join(root, "sessions"), CLOUDEX_HISTORY_SOURCE: "api-only",
  QWEN_SESSIONS_DIR: path.join(root, "qwen"), CLAUDE_SESSIONS_DIR: path.join(root, "claude"),
  CLOUDEX_STATE_DIR: root, CLAUDE_GATEWAY_MODEL_DISCOVERY: "0", FILE_ROOTS: root, DEFAULT_CWD: root,
  AUTH_TOKEN: "provider-only", PATH: root,
});
for (const key of ["CODEX_BIN", "CODEX_CLI_PATH", "QWEN_BIN", "CLAUDE_BIN", "CLOUDEX_AGENT_PROVIDER"]) delete process.env[key];

const { config } = await import("../src/config.js");
const { CodexClient } = await import("../src/codex-client.js");
const { QwenProvider } = await import("../src/qwen-provider.js");
const { ClaudeProvider } = await import("../src/claude-provider.js");
const { handle, errorResponse, subscribe } = await import("../src/server.js");

const binary = async file => {
  await fs.mkdir(path.dirname(file), { recursive: true });
  await fs.writeFile(file, "#!/bin/sh\nexit 87\n", { mode: 0o755 });
  return file;
};
async function selection(names = [], overrides = {}) {
  const bin = await fs.mkdtemp(path.join(root, "bin-"));
  for (const name of names) await binary(path.join(bin, name + (process.platform === "win32" ? ".exe" : "")));
  const env = process.env;
  try {
    process.env = { ...env, PATH: bin, ...overrides };
    return await import("../src/config.js?fixture=" + path.basename(bin));
  } finally {
    process.env = env;
  }
}

test("automatic selection uses all installed tools with Codex first and accurate availability", async () => {
  for (const [mode, names] of [
    ["codex", ["codex"]], ["claude", ["claude"]], ["qwen", ["qwen"]],
    ["codex-claude", ["codex", "claude"]], ["both", ["codex", "qwen"]],
    ["qwen-claude", ["qwen", "claude"]], ["all", ["codex", "qwen", "claude"]],
  ]) {
    const detected = await selection(names);
    detected.validateProviderCommands();
    assert.equal(detected.config.agentProvider, mode);
    assert.deepEqual(detected.config.providers, names);
    Object.assign(config, { agentProvider: mode, providers: names });
    const health = await request("/api/health");
    assert.equal(health.agentProvider, mode);
    assert.equal(health.qwenAvailable, names.includes("qwen"));
    assert.equal(health.claudeAvailable, names.includes("claude"));
    if (names.length > 1) assert.equal(health.mode, "multi-provider");
  }
});

test("explicit tools and executable paths win, and missing commands have actionable diagnostics", async () => {
  const selected = await selection(["codex", "qwen", "claude"], { CLOUDEX_AGENT_PROVIDER: "claude" });
  assert.deepEqual(selected.config.providers, ["claude"]);
  const codex = await binary(path.join(root, "custom codex"));
  const claude = await binary(path.join(root, "custom claude"));
  const custom = await selection([], { CODEX_BIN: codex, CLAUDE_BIN: claude });
  assert.equal(custom.config.agentProvider, "codex-claude");
  assert.equal(custom.config.codexBin, codex);
  assert.equal(custom.config.claudeBin, claude);
  for (const name of ["codex", "qwen", "claude"]) {
    const key = name.toUpperCase() + "_BIN";
    const missing = await selection([], { CLOUDEX_AGENT_PROVIDER: name, [key]: root });
    assert.throws(missing.validateProviderCommands, new RegExp(key));
  }
  await assert.rejects(selection([], { CLOUDEX_AGENT_PROVIDER: "missing" }), /CLOUDEX_AGENT_PROVIDER/);
});

test("PATH takes precedence over standalone and Desktop binaries, with a safe absent Desktop folder", async () => {
  const home = path.join(root, "standalone");
  const standalone = await binary(path.join(home, "packages", "standalone", "current", "bin", "codex"));
  const desktop = await binary(path.join(root, "Desktop CLI"));
  const override = { CODEX_HOME: home, CODEX_CLI_PATH: desktop };
  const command = (await selection(["codex"], override)).config.codexBin;
  assert.equal(path.basename(path.dirname(command)).startsWith("bin-"), true);
  assert.equal((await selection([], override)).config.codexBin, standalone);
  assert.equal((await selection([], { CODEX_CLI_PATH: desktop })).config.codexBin, desktop);
  if (process.platform === "darwin") {
    const bundled = await binary(path.join(root, "Library/Application Support/Claude-3p/claude-code/test/claude.app/Contents/MacOS/claude"));
    const detected = await selection(["codex"]);
    assert.equal(detected.config.agentProvider, "codex-claude");
    assert.equal(detected.config.claudeBin, bundled);
  }
});

test("the shell launcher delegates to foreground serve without separately bootstrapping a daemon", { skip: process.platform === "win32" }, async () => {
  const bin = await fs.mkdtemp(path.join(root, "launcher-"));
  const launcher = fileURLToPath(new URL("../../../start-cloudex.sh", import.meta.url));
  await fs.writeFile(path.join(bin, "node"), '#!/bin/sh\nprintf "%s\\n" "$@"\n', { mode: 0o755 });
  await binary(path.join(bin, "codex"));
  const result = execFileSync("/bin/bash", [launcher], { cwd: root, encoding: "utf8",
    env: { HOME: bin, AUTH_TOKEN: "fixture", PATH: bin + ":/bin:/usr/bin" } });
  assert.deepEqual(result.trim().split("\n"), ["apps/server/bin/cloudex.js", "serve", "--foreground"]);
});

async function request(route, body, expected = 200) {
  const req = body instanceof Readable ? body : Readable.from(body === undefined ? [] : [JSON.stringify(body)]);
  req.method = body === undefined ? "GET" : "POST";
  req.headers = { authorization: "Bearer provider-only" };
  const res = {
    writeHead(status) { this.status = status; },
    end(payload) { this.data = JSON.parse(payload); },
  };
  await handle(req, res, new URL(route, "http://localhost")).catch(error => errorResponse(res, error));
  assert.equal(res.status, expected, JSON.stringify(res.data));
  return res.data;
}

function providers(t, { offline = [], collision = false } = {}) {
  const writes = [];
  const scans = [];
  const reads = [];
  const models = name => {
    if (offline.includes(name)) throw new Error("Offline " + name);
    return { data: [{ id: name, model: name, displayName: name }] };
  };
  const ids = {
    codex: "0195ff83-9555-7882-b490-824c7db65001",
    qwen: "0195ff83-9555-7882-b490-824c7db65002",
    claude: "0195ff83-9555-7882-b490-824c7db65003",
  };
  const rows = (name, archived) => {
    if (offline.includes(name)) throw new Error("Offline " + name);
    return archived ? [] : [{ id: collision ? "conflicting" : ids[name], cwd: "/fixture",
      updatedAt: { codex: 1, qwen: 2, claude: 3 }[name], status: { type: "idle" } }];
  };
  const create = name => {
    writes.push(name);
    return { thread: { id: `created-${name}-${writes.length}`, status: { type: "idle" }, provider: name } };
  };
  t.mock.method(CodexClient.prototype, "listModels", async () => models("codex"));
  t.mock.method(CodexClient.prototype, "connectWithRetry", async () => { throw new Error("No real Codex connections"); });
  t.mock.method(CodexClient.prototype, "request", async (method, params) => {
    if (method === "thread/list") return { data: rows("codex", params.archived) };
    if (method === "thread/read") {
      reads.push("codex");
      return { thread: { id: params.threadId, status: { type: "idle" }, turns: [] } };
    }
    if (method === "thread/start") return create("codex");
    if (method === "turn/start") return { turn: { id: "accepted", status: "completed" } };
    if (method === "thread/unsubscribe") return {};
    throw new Error("unexpected method " + method);
  });
  for (const [name, provider] of [["qwen", QwenProvider], ["claude", ClaudeProvider]]) {
    t.mock.method(provider.prototype, "listModels", async () => models(name));
    t.mock.method(provider.prototype, "listThreads", async ({ archived }) => rows(name, archived));
    t.mock.method(provider.prototype, "readThread", async id => {
      reads.push(name);
      return { thread: { id, provider: name }, turns: [] };
    });
    t.mock.method(provider.prototype, "hasThread", async id => {
      scans.push(name);
      return id === ids[name];
    });
    t.mock.method(provider.prototype, "startThread", async () => create(name));
  }
  return { ids, reads, scans, writes };
}

test("mixed model and thread lists preserve routing without probing unrelated CLI histories", async t => {
  const { ids, reads, scans } = providers(t);
  for (const names of [["codex", "claude"], ["codex", "qwen"], ["codex", "qwen", "claude"], ["qwen", "claude"]]) {
    config.providers = names;
    const models = await request("/api/models");
    assert.deepEqual(models.data.map(model => model.provider), names);
    const list = await request("/api/threads");
    assert.deepEqual(list.data.map(thread => thread.provider), names.toReversed());
    for (const name of names) {
      reads.length = 0;
      await request(`/api/threads/${ids[name]}`);
      assert.ok(reads.length && reads.every(value => value === name));
    }
  }
  assert.deepEqual(scans, []);
});

test("partial failure retains the remaining provider's threads and models", async t => {
  providers(t, { offline: ["claude"] });
  config.providers = ["codex", "claude"];
  for (const route of ["/api/models", "/api/threads"]) {
    const result = await request(route);
    assert.deepEqual(result.data.map(row => row.provider), ["codex"]);
  }
});

test("new conversations use the selected provider or a compatible default, never a disabled provider", async t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { writes, reads, scans } = providers(t);
  config.providers = ["codex", "claude"];
  const opened = await request("/api/threads", { prompt: "default" }, 201);
  await request(`/api/threads/${opened.thread.id}`);
  assert.deepEqual(scans, []);
  assert.ok(reads.every(name => name === "codex"));
  await request("/api/threads", { provider: "claude", prompt: "selected" }, 201);
  for (const provider of ["qwen", "all", "", {}, "unknown"]) {
    await request("/api/threads", { provider, prompt: "do not send" }, 422);
  }
  config.providers = ["claude"];
  await request("/api/threads", { provider: "codex", prompt: "do not send" }, 422);
  await request("/api/threads", { prompt: "legacy" }, 201);
  config.providers = ["qwen"];
  await request("/api/threads", { provider: "claude", prompt: "do not send" }, 422);
  await request("/api/threads", { provider: "qwen", prompt: "selected" }, 201);
  assert.deepEqual(writes, ["codex", "claude", "claude", "qwen"]);
});

test("an ID shared by two listed providers cannot route a message to either tool", async t => {
  const { reads, writes, scans } = providers(t, { collision: true });
  config.providers = ["codex", "claude"];
  assert.deepEqual((await request("/api/threads")).data, []);
  assert.deepEqual((await request("/api/projects")).data, []);
  await request("/api/threads/conflicting", undefined, 409);
  await request("/api/threads/conflicting/message", { message: "not for either" }, 409);
  assert.deepEqual([...reads, ...writes, ...scans], []);
});

test("mixed projects keep Codex descendants under their own owner only", async t => {
  config.providers = ["codex", "claude"];
  const row = (id, parentThreadId) => ({ id, parentThreadId, cwd: "/fixture", status: { type: "active" } });
  t.mock.method(CodexClient.prototype, "request", async (method, { archived }) => {
    assert.equal(method, "thread/list");
    return { data: archived ? [] : [row("owner"), row("worker", "owner"),
      row("missing-parent", "other-tool"), row("shared-worker", "owner")] };
  });
  t.mock.method(ClaudeProvider.prototype, "listThreads", async ({ archived }) =>
    archived ? [] : [row("other-tool"), row("shared-worker")]);
  for (const list of [(await request("/api/threads")).data,
    (await request("/api/projects")).data.flatMap(project => project.threads)]) {
    assert.deepEqual(list.map(t => [t.id, t.subagents.map(child => child.id)]),
      [["owner", ["worker"]], ["other-tool", []]]);
    assert.equal(list[0].subagents[0].canAcceptDirectInput, false);
  }
  await request("/api/threads/shared-worker", undefined, 409);
});

test("on cold start a shared UUID cannot route a write before any list has loaded", async t => {
  const cli = "0195ff83-9555-7882-b490-824c7db65004";
  const api = "0195ff83-9555-7882-b490-824c7db65005";
  const local = "0195ff83-9555-7882-b490-824c7db65006";
  const calls = [];
  const writes = [];
  const previous = config.historySource;
  t.after(() => { config.historySource = previous; });
  config.providers = ["codex", "qwen", "claude"];
  t.mock.method(CodexClient.prototype, "request", async (method, params) => {
    calls.push([method, params]);
    return { thread: { id: params.threadId } };
  });
  for (const provider of [QwenProvider, ClaudeProvider]) {
    t.mock.method(provider.prototype, "hasThread", async id => id === cli || provider === ClaudeProvider);
    t.mock.method(provider.prototype, "sendMessage", async id => { writes.push(id); return {}; });
  }
  const send = id => request(`/api/threads/${id}/message`, { message: "never dispatch" }, 409);
  await send(cli);
  await send(api);
  config.historySource = "cli-local";
  await fs.mkdir(config.codexSessionsDir, { recursive: true });
  await fs.writeFile(path.join(config.codexSessionsDir, `rollout-2026-10-03T00-00-00-${local}.jsonl`), "");
  await send(local);
  assert.deepEqual(writes, []);
  assert.deepEqual(calls, [["thread/read", { threadId: api, includeTurns: false }]]);
});

test("a unique cold import routes without a full scan and a failed ownership check cannot send", async t => {
  config.providers = ["codex", "claude"];
  const id = "0195ff83-9555-7882-b490-824c7db65007";
  const route = `/api/threads/${id}/message`;
  const lookup = t.mock.method(ClaudeProvider.prototype, "hasThread", async () => true);
  const send = t.mock.method(ClaudeProvider.prototype, "sendMessage", async () => ({}));
  let offline = true;
  const read = t.mock.method(CodexClient.prototype, "request", async () => {
    if (offline) throw new Error("disconnected");
    throw Object.assign(new Error("thread not found"), { error: { code: -32602 } });
  });
  await request(route, { message: "unverified" }, 400);
  assert.equal(send.mock.callCount(), 0);
  offline = false;
  await request(route, { message: "verified" }, 202);
  await request(route, { message: "cached" }, 202);
  assert.equal(send.mock.callCount(), 2);
  assert.equal(lookup.mock.callCount(), 2);
  assert.equal(read.mock.callCount(), 2);
});

for (const warm of [false, true]) test(`a direct request shares discovery and waits for both owners (${warm ? "cached" : "new"} ID)`, async t => {
  config.providers = ["qwen", "claude"];
  const id = warm ? "0195ff83-9555-7882-b490-824c7db65009" : "0195ff83-9555-7882-b490-824c7db65008";
  const pending = Promise.withResolvers();
  const probes = [];
  let imported = !warm;
  for (const provider of [QwenProvider, ClaudeProvider]) {
    t.mock.method(provider.prototype, "listThreads", async () => {
      if (provider === ClaudeProvider && !imported) return [];
      if (provider === ClaudeProvider) await pending.promise;
      return [{ id, cwd: "/fixture" }];
    });
    t.mock.method(provider.prototype, "hasThread", async () => { probes.push(provider.name); return true; });
    t.mock.method(provider.prototype, "readThread", async () => assert.fail("ambiguous thread"));
  }
  if (warm) assert.equal((await request("/api/threads")).data.length, 1);
  imported = true;
  const discovery = Promise.all([
    request("/api/threads"),
    request(`/api/threads/${id}`, undefined, 409),
    request(`/api/threads/${id}/message`, { message: "avoid a stale route" }, 409),
  ]);
  setImmediate(pending.resolve);
  await discovery;
  assert.deepEqual(probes, []);
});

test("a new ownership conflict retires only the affected phone stream and discards a late detail", async t => {
  config.providers = ["qwen", "claude"];
  const id = "imported-later";
  const row = { id, cwd: "/fixture" };
  const started = Promise.withResolvers(), pending = Promise.withResolvers();
  let imported = false;
  t.mock.method(QwenProvider.prototype, "listThreads", async () => [row, { ...row, id: "unrelated" }]);
  t.mock.method(ClaudeProvider.prototype, "listThreads", async () => imported ? [row] : []);
  t.mock.method(QwenProvider.prototype, "readThread", async () => {
    started.resolve();
    await pending.promise;
    return { thread: row, turns: [] };
  });
  assert.equal((await request("/api/threads")).data.length, 2);
  const open = threadId => {
    const stream = new PassThrough();
    t.after(subscribe(threadId, stream, true));
    return stream;
  };
  const first = open(id), other = open("unrelated");
  const detail = request(`/api/threads/${id}`, undefined, 409);
  await started.promise;
  imported = true;
  const visible = (await request("/api/threads")).data;
  pending.resolve();
  await detail;
  assert.deepEqual(visible.map(t => t.id), ["unrelated"]);
  assert.ok(first.destroyed);
  assert.equal(other.destroyed, false);
  imported = false;
  assert.deepEqual((await request("/api/threads")).data.map(t => t.id), ["unrelated"]);
  await request(`/api/threads/${id}/message`, { message: "stale" }, 409);
});

test("global search drops an earlier match that became ambiguous during another read", async t => {
  config.providers = ["qwen", "claude"];
  const rows = ["early-hit", "later-hit"].map(id => ({ id, cwd: "/fixture" }));
  const paused = Promise.withResolvers(), release = Promise.withResolvers();
  let imported = false;
  t.mock.method(QwenProvider.prototype, "listThreads", async () => rows);
  t.mock.method(ClaudeProvider.prototype, "listThreads", async () => imported ? [rows[0]] : []);
  t.mock.method(QwenProvider.prototype, "readThread", async id => {
    if (id === rows[1].id) {
      paused.resolve();
      await release.promise;
    }
    return { thread: { id, cwd: "/fixture" }, turns: [{ id: "t", status: "completed",
      items: [{ type: "agentMessage", id: "reply", text: "word in " + id }] }] };
  });
  const result = request("/api/search/messages?q=word");
  await paused.promise;
  await new Promise(setImmediate);
  imported = true;
  await request("/api/threads");
  release.resolve();
  assert.deepEqual((await result).data.map(item => item.threadId), ["later-hit"]);
});

test("a newly imported owner invalidates a directory that is still being compressed", async t => {
  config.providers = ["qwen", "claude"];
  const row = { id: "compressed-import", cwd: "/fixture", preview: "private".repeat(800) };
  let imported = false;
  t.mock.method(QwenProvider.prototype, "listThreads", async () => [row]);
  t.mock.method(ClaudeProvider.prototype, "listThreads", async () => imported ? [row] : []);
  const req = { method: "GET", headers: { authorization: "Bearer provider-only", "accept-encoding": "gzip" } };
  const done = Promise.withResolvers();
  const res = { req, writeHead(status) { this.status = status; }, end(payload) { done.resolve(payload); } };
  await handle(req, res, new URL("http://localhost/api/threads"));
  assert.equal(res.status, undefined, "compression should still be in flight");
  imported = true;
  assert.deepEqual((await request("/api/threads")).data, []);
  const result = await done.promise;
  assert.equal(res.status, 409);
  assert.equal(JSON.parse(result).data, undefined);
});

test("a newly created conversation that collides with another provider cannot be opened or sent twice", async t => {
  config.providers = ["qwen", "claude"];
  const row = { id: "created-over-import", cwd: "/fixture" };
  t.mock.method(QwenProvider.prototype, "listThreads", async () => [row]);
  t.mock.method(ClaudeProvider.prototype, "listThreads", async () => []);
  const create = t.mock.method(ClaudeProvider.prototype, "startThread", async () => ({ thread: row }));
  await request("/api/threads");
  const data = { provider: "claude", prompt: "once", clientUserMessageId: "creation-with-collision" };
  for (let i = 0; i < 2; i++) {
    const reply = await request("/api/threads", data, 409);
    assert.equal(reply.sendUnconfirmed, true);
    assert.equal(reply.thread, undefined);
  }
  assert.equal(create.mock.callCount(), 1);
});

test("an import during the archive read cannot pause or archive a local conversation", async t => {
  config.providers = ["qwen", "claude"];
  const row = { id: "archive-conflict", cwd: "/fixture" };
  const started = Promise.withResolvers(), release = Promise.withResolvers();
  let imported = false;
  t.mock.method(QwenProvider.prototype, "listThreads", async () => [row]);
  t.mock.method(ClaudeProvider.prototype, "listThreads", async () => imported ? [row] : []);
  t.mock.method(QwenProvider.prototype, "readThread", async () => {
    started.resolve();
    await release.promise;
    return { thread: row };
  });
  const archive = t.mock.method(QwenProvider.prototype, "archiveThread", async () => ({}));
  await request("/api/threads");
  const pending = request("/api/threads/archive-conflict/archive", {}, 409);
  await started.promise;
  imported = true;
  await request("/api/threads");
  release.resolve();
  await pending;
  assert.equal(archive.mock.callCount(), 0);
  await request("/api/threads/archive-conflict/queue", undefined, 409);
});

// Discover a second owner on demand without opening a socket or touching the user's CLI.
async function mixedDirectory(t, rows, rpc) {
  config.providers = ["codex", "claude"];
  let peer, imported;
  t.mock.method(CodexClient.prototype, "ensureConnected", async () => {});
  t.mock.method(CodexClient.prototype, "request", async function(method, params, check) {
    peer = this;
    if (method === "thread/list" && !params.includedThreadIds) return { data: params.archived ? [] : rows };
    if (method === "thread/unsubscribe") return {};
    return rpc(method, params, check);
  });
  t.mock.method(ClaudeProvider.prototype, "listThreads", async ({ archived }) =>
    imported?.archived === archived ? [{ id: imported.id, cwd: "/fixture" }] : []);
  await request("/api/threads");
  peer.socket = { closed: false };
  t.after(() => { peer.socket = null; peer.emit("disconnected"); });
  return { peer, async conflict(id, archived = false) {
    imported = { id, archived };
    await request("/api/threads?archived=" + archived);
  } };
}

for (const [index, step] of ["read-state", "thread/readState/update", "thread/resume", "turn/start", "queue"].entries()) {
  test(`an import before dispatch blocks ${step} without a write`, { timeout: 3000 }, async t => {
    t.mock.timers.enable({ apis: ["setTimeout"] });
    const id = "0195ff83-9555-7882-b490-824c7db650" + (10 + index);
    const row = { id, cwd: "/fixture", status: { type: "idle" } };
    const started = Promise.withResolvers(), release = Promise.withResolvers();
    const sent = [];
    const { conflict } = await mixedDirectory(t, [row], async (method, params, check) => {
      if (method === step || (step === "read-state" && method === "thread/list")
          || (step === "queue" && method === "thread/read")) {
        started.resolve();
        await release.promise;
      }
      check?.();
      if (method === "thread/list") return { data: [row], readStates: { [id]: { revision: "r1", firstUnread: null } } };
      if (method === "thread/read") return { thread: row };
      if (method !== "thread/resume" || step === method) sent.push(method);
      if (method === "thread/resume") return { thread: row };
      if (method === "thread/readState/update") return { readState: { revision: "r2", firstUnread: null } };
      return { turn: { id: "t", status: "completed" } };
    });
    const action = step === "thread/readState/update" ? "read-state"
      : step === "read-state" || step === "queue" ? step : "message";
    const payload = action === "read-state" ? { operation: "read", expectedRevision: "r1" }
      : action === "queue" ? { action: "pause" } : { message: "never send" };
    const pending = request(`/api/threads/${id}/${action}`, payload, 409);
    await started.promise;
    await conflict(id);
    release.resolve();
    await pending;
    assert.deepEqual(sent, []);
    await request(`/api/threads/${id}/queue`, undefined, 409);
  });
}

test("a late import after dispatch hides the reply and cannot release the message ID", async t => {
  const row = { id: "import-after-send", cwd: "/fixture" };
  const started = Promise.withResolvers(), release = Promise.withResolvers();
  let writes = 0;
  const { peer, conflict } = await mixedDirectory(t, [row], async method => {
    if (method === "thread/read" || method === "thread/resume") return { thread: row };
    assert.equal(method, "turn/start");
    writes++;
    started.resolve();
    await release.promise;
    return { turn: { id: "hidden-receipt", status: "completed" } };
  });
  const route = "/api/threads/" + row.id + "/message";
  const data = { message: "send once", clientUserMessageId: "once-after-import" };
  const pending = request(route, data, 409);
  await started.promise;
  await conflict(row.id);
  release.resolve();
  const result = await pending;
  assert.equal(result.sendUnconfirmed, true);
  assert.doesNotMatch(JSON.stringify(result), /hidden-receipt/);
  peer.emit("notification", { method: "account/updated", params: {} });
  assert.equal((await request(route, data, 409)).sendUnconfirmed, true);
  assert.equal(writes, 1);
});

async function mobileEvents(t) {
  const stream = new PassThrough();
  stream.writeHead = () => {};
  const events = [];
  stream.on("data", chunk => {
    const match = chunk.toString().match(/event: (.+)\ndata: (.+)\n/);
    if (match) events.push([match[1], JSON.parse(match[2])]);
  });
  t.after(() => stream.emit("close"));
  await handle({ method: "GET", headers: { authorization: "Bearer provider-only" } }, stream,
    new URL("http://localhost/api/events?view=mobile"));
  return events;
}

test("an archived import hides only the conflicting subtree and withdraws its phone prompts", async t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const row = (id, parentThreadId) => ({ id, parentThreadId, cwd: "/fixture", status: { type: "active" } });
  const parent = row("parent");
  const { peer, conflict } = await mixedDirectory(t, [parent, row("worker", "parent"), row("nested", "worker"),
    row("hidden", "nested"), row("safe", "worker")], async method => {
    assert.equal(method, "thread/read");
    return { thread: { ...parent, turns: [] } };
  });
  const replies = [];
  peer.socket.send = value => replies.push(JSON.parse(value));
  const events = await mobileEvents(t);
  const prompt = (id, threadId, method = "tool/requestUserInput") =>
    peer.onMessage(JSON.stringify({ id, method, params: { threadId, questions: [], command: "fixture" } }));
  prompt(801, "nested");
  prompt(802, "nested", "item/commandExecution/requestApproval");
  prompt(803, "safe");
  const [input, safe] = (await request("/api/inputs")).data;
  const [approval] = (await request("/api/approvals")).data;
  const upload = Readable.from((async function* () {
    yield '{"answers":{},';
    await conflict("nested", true);
    yield `"requestKey":"${input.requestKey}"}`;
  })());
  await request("/api/inputs/801/respond", upload, 409);
  const { thread } = await request("/api/threads/parent");
  assert.deepEqual(thread.subagents[0].subagents.map(child => child.id), ["safe"]);
  for (const [kind, pending] of [["input", input], ["approval", approval]]) {
    const withdrawn = events.filter(([name]) => name === kind + "/resolved");
    assert.deepEqual(withdrawn, [[kind + "/resolved", { id: pending.id, requestKey: pending.requestKey }]]);
    await request(`/api/${kind}s/${pending.id}/respond`, {
      requestKey: pending.requestKey, answers: {}, decision: "accept",
    }, 409);
    assert.ok(peer.pendingServerRequests.has(pending.id), "the desktop can still answer");
  }
  assert.deepEqual(replies, []);
  events.length = 0;
  prompt(804, "nested");
  prompt(805, "nested", "item/commandExecution/requestApproval");
  assert.deepEqual((await request("/api/inputs")).data, [safe]);
  assert.deepEqual((await request("/api/approvals")).data, []);
  const health = await request("/api/health");
  assert.equal(health.pendingApprovalCount, 0);
  assert.equal(health.pendingInputCount, 1);
  const replay = await mobileEvents(t);
  assert.deepEqual(replay.filter(([name]) => name.endsWith("/requested")), [["input/requested", safe]]);
  peer.onMessage(JSON.stringify({ method: "serverRequest/resolved", params: { requestId: 802, threadId: "nested" } }));
  assert.deepEqual(events, []);
  await request("/api/inputs/803/respond", { requestKey: safe.requestKey, answers: {} });
  assert.deepEqual(replies, [{ id: 803, result: { answers: {} } }]);
});

test("Qwen and Claude guard creation and continuation, including accepted, rejected and uncertain writes", async t => {
  for (const [name, provider] of [["qwen", QwenProvider], ["claude", ClaudeProvider]]) {
    config.providers = [name];
    const created = { thread: { id: name + "-existing" }, turn: { id: "t" } };
    const start = t.mock.method(provider.prototype, "startThread", async () => created);
    const send = t.mock.method(provider.prototype, "sendMessage", async (_, { prompt }) => {
      if (prompt === "reject") throw Object.assign(new Error("rejected"), { status: 422 });
      if (prompt === "uncertain") throw new Error("lost response");
      return created;
    });
    const body = { provider: name, prompt: "once", clientUserMessageId: name + "-create" };
    await request("/api/threads", { ...body, clientUserMessageId: "" }, 422);
    await request("/api/threads", body, 201);
    assert.equal((await request("/api/threads", body, 409)).sendUnconfirmed, true);
    assert.equal(start.mock.callCount(), 1);
    const route = `/api/threads/${created.thread.id}/message`;
    const post = { message: "once", clientUserMessageId: name + "-post" };
    await request(route, { ...post, clientUserMessageId: {} }, 422);
    await request(route, { ...post, message: "reject" }, 422);
    await request(route, post, 202);
    assert.equal((await request(route, post, 409)).sendUnconfirmed, true);
    const uncertain = { message: "uncertain", clientUserMessageId: name + "-unsure" };
    assert.equal((await request(route, uncertain, 400)).sendUnconfirmed, true);
    assert.equal((await request(route, uncertain, 409)).sendUnconfirmed, true);
    await request(route, { message: "legacy" }, 202);
    assert.equal(send.mock.callCount(), 4);
  }
});

test("in-flight CLI writes cannot be submitted twice", async t => {
  for (const [name, provider] of [["qwen", QwenProvider], ["claude", ClaudeProvider]]) {
    config.providers = [name];
    const started = Promise.withResolvers();
    const pending = Promise.withResolvers();
    const send = t.mock.method(provider.prototype, "sendMessage", async () => {
      started.resolve();
      return pending.promise;
    });
    const route = `/api/threads/${name}-in-flight/message`;
    const body = { message: "one", clientUserMessageId: "in-flight" };
    const first = request(route, body, 202);
    await started.promise;
    const duplicate = request(route, body, 409);
    await new Promise(resolve => setImmediate(resolve));
    pending.resolve({ turn: { id: "sent" } });
    await Promise.all([first, duplicate]);
    assert.equal(send.mock.callCount(), 1);
  }
});
