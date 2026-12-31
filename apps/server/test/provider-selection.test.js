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
  const req = Readable.from(body === undefined ? [] : [JSON.stringify(body)]);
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
