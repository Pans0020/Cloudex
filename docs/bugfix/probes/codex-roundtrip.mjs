// On macOS, from the repository root after npm ci:
// node docs/bugfix/probes/codex-roundtrip.mjs /absolute/path/to/codex [cli-local|api-only] [--subagents]
import assert from "node:assert/strict";
import { spawn, execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import { pathToFileURL } from "node:url";
import path from "node:path";
import { setTimeout as delay } from "node:timers/promises";

const args = process.argv.slice(3);
const subagents = args.includes("--subagents");
const [mode = "cli-local", extra] = args.filter(arg => arg !== "--subagents");
assert.equal(extra, undefined);
assert.ok(["cli-local", "api-only"].includes(mode));
assert.equal(process.platform, "darwin");
assert.ok(path.isAbsolute(process.argv[2]), "Provide an absolute path to the Codex binary");
const binary = fs.realpathSync(process.argv[2]);
const controller = path.resolve("apps/server/src/server.js");
fs.accessSync(controller);
const work = fs.mkdtempSync(path.join(process.env.HOME, "Library/Caches/cloudex-probe-"));
const home = path.join(work, "home"), project = path.join(work, "project");
const socket = path.join(work, "server.sock");
const wrapper = path.join(work, "proxy");
const token = randomUUID();
const env = {
  PATH: "/usr/bin:/bin:/usr/sbin:/sbin", HOME: home, CODEX_HOME: path.join(home, ".codex"),
  TMPDIR: path.join(work, "temp"), LANG: "en_US.UTF-8", TERM: "dumb", CODEX_BIN: wrapper, CODEX_CONTROL_SOCKET: socket,
  CLOUDEX_AGENT_PROVIDER: "codex", CLOUDEX_HISTORY_SOURCE: mode, FILE_ROOTS: project,
  DEFAULT_CWD: project, CLOUDEX_STATE_DIR: path.join(work, "state"),
  HOST: "127.0.0.1", PORT: "0", AUTH_TOKEN: token, TEST_CODEX_BIN: binary,
  HTTP_PROXY: "http://127.0.0.1:1", HTTPS_PROXY: "http://127.0.0.1:1", NO_PROXY: "127.0.0.1,localhost",
};
const profile = '(version 1)(allow default)(deny network-outbound (remote ip "*:*"))(allow network-outbound (remote ip "localhost:*"))';
function start(executable, args) {
  const child = spawn("/usr/bin/sandbox-exec", ["-p", profile, executable, ...args], {
    cwd: project, env, stdio: ["ignore", "pipe", "pipe"],
  });
  children.unshift(child);
  return child;
}
const children = [];
async function until(check, label, timeout = 12000) {
  const end = performance.now() + timeout;
  do {
    const result = await check();
    if (result) return result;
    assert.ok(children.every(c => c.exitCode === null && c.signalCode === null), "Subprocess stopped during " + label);
    await delay(50);
  } while (performance.now() < end);
  throw new Error("Timeout during " + label);
}

const calls = [];
const childPrompt = "只输出合成子任务回执，不执行命令，不使用其他工具。";
const childGate = Promise.withResolvers();
let spawnError;
const mock = http.createServer(async (req, res) => {
  if (req.method !== "POST" || !req.url.startsWith("/v1/responses")) return res.writeHead(404).end();
  let data = "";
  for await (const chunk of req) data += chunk;
  const input = JSON.parse(data);
  const number = calls.push(input);
  const id = "msg_" + number;
  const response = { id: "resp_" + number, object: "response", status: "in_progress", model: input.model, output: [] };
  const item = { type: "message", role: "assistant", id, phase: "final_answer", content: [] };
  const part = { type: "output_text", text: "", annotations: [] };
  res.writeHead(200, { "Content-Type": "text/event-stream", "cache-control": "no-cache" });
  const send = (type, props) => res.write("event: " + type + "\ndata: " + JSON.stringify({ type, ...props }) + "\n\n");
  function finish(output) {
    send("response.output_item.done", { output_index: 0, item: output });
    response.output.push(output);
    response.status = "completed";
    response.usage = { input_tokens: 12, output_tokens: 4, total_tokens: 16 };
    send("response.completed", { response });
    res.end();
  }
  send("response.created", { response });
  if (subagents && number === 1) {
    const group = input.tools?.find(tool => tool.type === "namespace" && tool.tools?.some(t => t.name === "spawn_agent"));
    const tool = (group?.tools ?? input.tools)?.find(t => t.type === "function" && t.name === "spawn_agent");
    if (!tool?.parameters?.properties?.message) {
      spawnError = new Error("Peer did not advertise spawn_agent(message)");
      return res.end();
    }
    const call = { type: "function_call", id: "fc_1", call_id: "call_spawn", namespace: group?.name,
      name: tool.name, arguments: "" };
    send("response.output_item.added", { output_index: 0, item: call });
    call.arguments = JSON.stringify({ message: childPrompt });
    send("response.function_call_arguments.delta", { output_index: 0, item_id: call.id, delta: call.arguments });
    send("response.function_call_arguments.done", { output_index: 0, item_id: call.id, arguments: call.arguments });
    return finish(call);
  }
  // Hold only the real child request. The parent's follow-up and the child
  // can reach the mock in either order.
  const child = subagents && input.input.some(row => row.role === "user" && row.content?.some?.(part => part.text === childPrompt));
  if (child) await childGate.promise;
  send("response.output_item.added", { output_index: 0, item });
  const at = { item_id: id, output_index: 0, content_index: 0 };
  send("response.content_part.added", { ...at, part });
  if (!child) await delay(150);
  for (const delta of child ? ["合成", "子任务回执"] : ["本地", "回执 ", String(number)]) {
    send("response.output_text.delta", { ...at, delta });
    part.text += delta;
    if (!child) await delay(55);
  }
  send("response.output_text.done", { ...at, text: part.text });
  send("response.content_part.done", { ...at, part });
  item.content.push(part);
  finish(item);
});
let logs = "", base = "";
async function probe() {
  fs.mkdirSync(env.CODEX_HOME, { recursive: true });
  fs.mkdirSync(project);
  fs.mkdirSync(env.TMPDIR);
  await new Promise(resolve => mock.listen(0, "127.0.0.1", resolve));
  fs.writeFileSync(path.join(env.CODEX_HOME, "config.toml"), [
    'cli_auth_credentials_store = "file"', 'model_provider = "local_fixture"', 'model = "gpt-5.4"',
    'approval_policy = "never"', 'sandbox_mode = "read-only"', 'check_for_update_on_startup = false',
    '[analytics]', 'enabled = false', '[model_providers.local_fixture]', 'name = "Local Fixture"',
    'base_url = "http://127.0.0.1:' + mock.address().port + '/v1"', 'wire_api = "responses"',
    'requires_openai_auth = false', 'supports_websockets = false', 'request_max_retries = 0', 'stream_max_retries = 0',
  ].join("\n"));
  fs.writeFileSync(wrapper, [
    "#!/bin/sh", "set -eu",
    '[ "$#" -eq 4 ] && [ "$1" = app-server ] && [ "$2" = proxy ] && [ "$3" = --sock ] && [ "$4" = "$CODEX_CONTROL_SOCKET" ] || exit 95',
    'exec "$TEST_CODEX_BIN" "$@"', "",
  ].join("\n"), { mode: 0o700 });
  const version = execFileSync("/usr/bin/sandbox-exec", ["-p", profile, binary, "--version"], { env, cwd: project, encoding: "utf8" }).trim();
  console.log(version, mode);
  const peer = start(binary, ["app-server", "--listen", "unix://" + socket]);
  peer.stdout.resume();
  peer.stderr.on("data", c => { logs += c; });
  await until(() => fs.existsSync(socket), "Unix control socket");
  if (subagents && mode === "api-only") {
    // A remote child must be discoverable without a shared local index.
    env.CODEX_HOME = path.join(work, "controller-home");
    fs.mkdirSync(env.CODEX_HOME);
  }
  const cloudex = start(process.execPath, [controller]);
  cloudex.stdout.on("data", c => { base ||= String(c).match(/listening on (http:\/\/127\.0\.0\.1:\d+)/)?.[1]; });
  cloudex.stderr.on("data", c => { logs += c; });
  await until(() => base, "HTTP server");
  const headers = { authorization: "Bearer " + token, "content-type": "application/json" };
  async function httpCall(route, body) {
    const res = await fetch(base + "/api/" + route, { headers, signal: AbortSignal.timeout(10000),
      ...(body ? { method: "POST", body: JSON.stringify(body) } : {}) });
    const json = await res.json();
    assert.ok(res.ok && !json.sendError, route + " " + res.status + " " + (json.error || json.sendError || "failed"));
    return json;
  }
  await until(async () => (await httpCall("health")).codexConnected, "initialize");
  async function events(route) {
    const stream = await fetch(base + "/api/" + route, { headers, signal: AbortSignal.timeout(15000) });
    const reader = stream.body.pipeThrough(new TextDecoderStream()).getReader();
    let buffer = "";
    async function nextEvent() {
      while (!buffer.includes("\n\n")) {
        const chunk = await reader.read();
        assert.ok(!chunk.done);
        buffer += chunk.value;
      }
      const pos = buffer.indexOf("\n\n");
      const block = buffer.slice(0, pos);
      buffer = buffer.slice(pos + 2);
      return { name: block.match(/^event: (.+)$/m)?.[1], data: JSON.parse(block.match(/^data: (.+)$/m)?.[1] || "null") };
    }
    return { nextEvent, reader };
  }
  const empty = await httpCall("projects");
  assert.equal(empty.total, 0);
  if (mode === "api-only") assert.match(empty.directoryScope, /^[a-f0-9-]{36}$/);
  else assert.equal(empty.directoryScope, undefined);
  const modes = await httpCall("collaboration-modes");
  console.log("Connected, modes", modes.data.map(m => m.mode));
  const settings = { model: "gpt-5.4", approvalPolicy: "never", sandbox: "read-only" };
  if (subagents) {
    const global = await events("events?view=mobile");
    const root = await httpCall("threads", { ...settings, cwd: project, clientUserMessageId: randomUUID(),
      prompt: "请创建一个子任务生成合成文字，并输出合成主任务回执。不执行命令或其他操作。" });
    const output = await until(() => {
      if (spawnError) throw spawnError;
      return calls.flatMap(call => call.input).find(row => row.type === "function_call_output" && row.call_id === "call_spawn");
    }, "spawn_agent result");
    const { agent_id: childID } = JSON.parse(output.output);
    assert.ok(childID && childID !== root.thread.id, "Missing spawn_agent ID");
    function checkChild(child) {
      assert.ok(child, "Missing child in thread detail");
      assert.equal(child.id, childID);
      assert.equal(child.parentThreadId, root.thread.id);
      assert.equal(child.canAcceptDirectInput, false);
    }
    function childFrom(projects, rows) {
      assert.equal(projects.directoryScope, empty.directoryScope);
      const roots = rows.flatMap(project => project.threads);
      if (!roots.length) return;
      assert.deepEqual(roots.map(t => t.id), [root.thread.id]);
      assert.equal(projects.total, 1);
      if (!roots[0].subagents.length) return;
      assert.equal(roots[0].subagents.length, 1);
      const child = roots[0].subagents[0];
      checkChild(child);
      return child;
    }
    async function pushed(status) {
      for (;;) {
        const { name, data } = await global.nextEvent();
        if (name !== "threads/changed") continue;
        const child = childFrom(data, data.projects);
        if (child?.agentStatus === status) return;
      }
    }
    async function checkStatus(status) {
      const projects = await httpCall("projects");
      if (childFrom(projects, projects.data)?.agentStatus !== status) return false;
      const page = await httpCall("threads/" + childID + "?view=compact");
      checkChild(page.thread);
      if (page.thread.agentStatus !== status) return false;
      if (status === "completed") {
        const turn = page.turns.at(-1);
        if (turn?.status !== "completed") return false;
        assert.ok(turn.items.some(item => item.type === "agentMessage" && item.text === "合成子任务回执"));
      }
      return true;
    }
    // No polling while waiting for a transition. A page read must not be
    // what triggers discovery of the child or its final state.
    await pushed("active");
    await until(() => checkStatus("active"), "active child");
    const start = performance.now();
    childGate.resolve();
    await pushed("completed");
    console.log("Child response released to completed SSE", (performance.now() - start).toFixed(1), "ms");
    await global.reader.cancel();
    await until(() => checkStatus("completed"), "completed child");
    const parent = await httpCall("threads/" + root.thread.id + "?view=compact");
    checkChild(parent.thread.subagents[0]);
    assert.equal(parent.thread.subagents[0].agentStatus, "completed");
    console.log("spawn_agent, sole parent, active → completed and read-only child history OK");
    return;
  }
  const ids = [randomUUID(), randomUUID(), randomUUID()];
  const first = await httpCall("threads", { ...settings, cwd: project, clientUserMessageId: ids[0], prompt: "第一轮" });
  assert.ok(first.turn.id);
  const thread = "threads/" + first.thread.id;
  async function completed(id, index) {
    return await until(async () => {
      if ((await httpCall("health")).ownedRunningThreadCount) return false;
      const page = await httpCall(id + "?view=compact");
      const turn = page.turns[index];
      if (turn?.status === "failed") throw new Error("Failed turn " + JSON.stringify(turn.error));
      if (turn?.status === "completed") return page;
    }, "turn " + (index + 1));
  }
  function checkPage(page, indexes) {
    const prompts = ["第一轮", "需要修改的原文", "修改后的内容"];
    assert.equal(page.turns.length, indexes.length);
    for (const [i, index] of indexes.entries()) {
      const { items, status } = page.turns[i];
      assert.equal(status, "completed");
      assert.deepEqual(items.map(item => item.type), ["userMessage", "agentMessage"]);
      assert.ok(items[0].id);
      assert.equal(items[0].content[0].text, prompts[index]);
      assert.equal(items[1].text, "本地回执 " + (index + 1));
      assert.equal(items[0].clientId, ids[index], "Receipt " + index);
    }
  }
  checkPage(await completed(thread, 0), [0]);
  assert.equal((await httpCall("projects")).total, 1);
  assert.equal((await httpCall("health")).threadReadState, true);
  const receipt = async () => (await httpCall("read-states")).data[first.thread.id];
  const unread = await until(receipt, "first durable read state");
  assert.deepEqual(unread.firstUnread, { type: "turn", turnId: first.turn.id });
  const mark = (operation, expectedRevision) => httpCall(thread + "/read-state", { operation, expectedRevision });
  const global = await events("events?view=mobile");
  const ready = await global.nextEvent();
  assert.equal(ready.name, "ready");
  assert.equal(ready.data.directoryScope, empty.directoryScope);
  const read = await mark("read", unread.revision);
  let receiptEvent;
  do { receiptEvent = await global.nextEvent(); } while (receiptEvent.name !== "readStates/changed");
  assert.deepEqual(receiptEvent.data, {});
  await global.reader.cancel();
  console.log("Consistent directory scope and private read-state refresh signal OK");
  assert.equal(read.threadId, first.thread.id);
  assert.equal(read.readState.firstUnread, null);
  assert.deepEqual(await receipt(), read.readState);
  await assert.rejects(mark("unread", unread.revision), /409/);
  assert.deepEqual(await receipt(), read.readState);
  const manual = await mark("unread", read.readState.revision);
  assert.deepEqual(manual.readState.firstUnread, { type: "threadStart" });
  assert.deepEqual(await receipt(), manual.readState);
  await mark("read", manual.readState.revision);
  console.log("First unread turn, explicit read/unread and stale revision conflict OK");
  const initial = await httpCall(thread + "?view=compact&sync=1");
  const { nextEvent, reader } = await events(thread + "/stream?view=mobile");
  while ((await nextEvent()).name !== "read-only") {}
  const goalPath = thread + "/goal";
  assert.ok((await httpCall("health")).threadGoal);
  assert.deepEqual(await httpCall(goalPath), { goal: null });
  // A second client seeds a paused goal on the disposable server. Cloudex
  // itself can only read this goal. No paid model or user login is present.
  async function seedGoal(method, fields) {
    const cmd = [
      'import { CodexClient } from ' + JSON.stringify(pathToFileURL(path.resolve("apps/server/src/codex-client.js")).href),
      'const client = new CodexClient();',
      'try { await client.start(); await client.request(' + JSON.stringify("thread/goal/" + method) + ', ' +
        JSON.stringify({ threadId: first.thread.id, origin: "user", ...fields }) + '); } finally { await client.stop(); }',
    ].join("\n");
    const direct = start(process.execPath, ["--input-type=module", "-e", cmd]);
    direct.stdout.resume();
    direct.stderr.on("data", c => { logs += c; });
    assert.equal(await new Promise(resolve => direct.once("exit", resolve)), 0);
    children.splice(children.indexOf(direct), 1);
  }
  const fields = { objective: "验证离线地图", status: "paused", tokenBudget: 10000 };
  await seedGoal("set", fields);
  const { goal } = await httpCall(goalPath);
  assert.equal(goal.threadId, first.thread.id);
  for (const [key, value] of Object.entries(fields)) assert.equal(goal[key], value);
  assert.equal(goal.timeUsedSeconds, 0);
  assert.equal(goal.tokensUsed, 0);
  await seedGoal("clear", {});
  assert.deepEqual(await httpCall(goalPath), { goal: null });
  console.log("Read-only goal, paused budget and clear OK");
  const second = await httpCall(thread + "/message", { ...settings, clientUserMessageId: ids[1], message: "需要修改的原文" });
  let streamed = "";
  const goalEvents = [];
  for (;;) {
    const { name, data } = await nextEvent();
    if (name !== "notification") continue;
    if (data.method.startsWith("thread/goal/")) {
      assert.equal(data.params.threadId, first.thread.id);
      if (data.method.endsWith("/updated")) assert.deepEqual(data.params.goal, goal);
      // The desktop peer can repeat "cleared" when a new turn starts.
      if (goalEvents.at(-1) !== data.method) goalEvents.push(data.method);
    }
    if (data.method === "item/agentMessage/delta") streamed += data.params.delta;
    if (data.method === "turn/completed" && data.params.turn.id === second.turn.id) break;
  }
  await reader.cancel();
  assert.deepEqual(goalEvents, ["thread/goal/updated", "thread/goal/cleared"]);
  assert.equal(streamed, "本地回执 2");
  const source = await completed(thread, 1);
  checkPage(source, [0, 1]);
  assert.deepEqual((await receipt()).firstUnread, { type: "turn", turnId: second.turn.id });
  const sync = await httpCall(thread + "?view=compact&sync=1&base=" + initial.syncToken);
  assert.equal(sync.retained[first.turn.id], 2);
  const earlier = await httpCall(thread + "?limit=1&before=" + second.turn.id);
  checkPage(earlier, [0]);
  console.log("Stream, client receipts, page anchor and incremental history OK");
  const edited = await httpCall(thread + "/fork", { ...settings, position: "before", turnId: second.turn.id,
    sourceItemId: source.turns[1].items[0].id, clientUserMessageId: ids[2], message: "修改后的内容" });
  assert.notEqual(edited.thread.id, first.thread.id);
  const branch = "threads/" + edited.thread.id;
  checkPage(await completed(branch, 1), [0, 2]);
  checkPage(await httpCall(thread + "?view=compact"), [0, 1]);
  assert.equal((await httpCall("projects")).total, 2);
  assert.equal(calls.length, 3);
  const forkInput = JSON.stringify(calls.at(-1).input);
  assert.ok(forkInput.includes("第一轮") && forkInput.includes("修改后的内容") && !forkInput.includes("需要修改的原文"));
  console.log("Edited branch, model context and unchanged original OK");
  const search = async q => (await httpCall("search/messages?q=" + encodeURIComponent(q))).data;
  const directory = async (route, q) => (await httpCall(route + "/message-index?q=" + encodeURIComponent(q))).data;
  const inherited = await search("第一轮");
  assert.deepEqual(inherited.map(row => row.threadId).sort(), [first.thread.id, edited.thread.id].sort());
  assert.ok(inherited.every(row => row.turnId === first.turn.id && row.role === "user"));
  const oldAnswer = await search("本地回执  2");
  assert.deepEqual(oldAnswer.map(row => [row.threadId, row.turnId, row.role]), [[first.thread.id, second.turn.id, "assistant"]]);
  assert.deepEqual((await directory(branch, "回执 1")).map(row => row.text), ["第一轮", "本地回执 1"]);
  assert.deepEqual((await directory(branch, "修改后的")).map(row => row.text), ["修改后的内容", "本地回执 3"]);
  assert.deepEqual(await directory(branch, "需要修改的原文"), []);
  console.log("Global and paired search across original and inherited content OK");
  const health = await httpCall("health");
  assert.ok(health.threadRename && health.threadUnarchive);
  const summary = async () => (await httpCall("projects")).data.flatMap(p => p.threads).find(t => t.id === first.thread.id);
  for (const name of ["重新命名", "查看路线 · 2"]) {
    const changed = await httpCall(thread + "/rename", { name });
    assert.equal(changed.name, name);
    await until(async () => (await summary())?.name === name, "updated title");
    assert.equal((await httpCall(thread)).thread.name, name);
  }
  await httpCall(thread + "/archive", { archiveScope: mode === "cli-local" ? "cloudex" : "codex", provider: "codex" });
  const archived = await until(async () => (await httpCall("threads?archived=true")).data.find(t => t.id === first.thread.id), "archive");
  assert.equal(archived.archiveScope, mode === "cli-local" ? "cloudex" : "codex");
  assert.ok(!await summary());
  assert.equal(await receipt(), undefined);
  assert.deepEqual((await search("第一轮")).map(row => row.threadId), [edited.thread.id]);
  const recovery = await httpCall(thread + "/unarchive", { archiveScope: archived.archiveScope, provider: "codex" });
  assert.equal(recovery.archived, false);
  await until(async () => !!await summary(), "restore");
  assert.equal((await summary()).name, "查看路线 · 2");
  assert.ok(await receipt());
  checkPage(await httpCall(thread + "?view=compact"), [0, 1]);
  assert.equal(calls.length, 3);
  console.log("Rename twice, archive and restore OK");

  async function forkAt(parent, turnId, position, message, expected) {
    const result = await httpCall(parent + "/fork", {
      ...settings, position, turnId, clientUserMessageId: randomUUID(), message,
    });
    const route = "threads/" + result.thread.id;
    const page = await completed(route, expected.length);
    assert.equal(page.thread.forkedFromId, parent.split("/").at(-1));
    assert.deepEqual(page.turns.map(t => t.items[0]?.content?.[0]?.text), [...expected, message]);
    const older = await httpCall(route + "?limit=1&view=compact");
    assert.equal(older.turns.at(-1).id, result.turn.id);
    assert.equal(older.hasMoreBefore, !!expected.length);
    return { route, id: result.turn.id };
  }
  await forkAt(branch, edited.turn.id, "before", "再次编辑第二轮", ["第一轮"]);
  await forkAt(branch, first.turn.id, "before", "修改首轮", []);
  const through = await forkAt(branch, edited.turn.id, "through", "在编辑后继续", ["第一轮", "修改后的内容"]);
  const extra = await forkAt(through.route, through.id, "before", "从第三轮接续", ["第一轮", "修改后的内容"]);
  await forkAt(extra.route, edited.turn.id, "before", "从孙分支修改第二轮", ["第一轮"]);
  await forkAt(extra.route, first.turn.id, "through", "从孙分支的首轮继续", ["第一轮"]);
  assert.equal(calls.length, 9);
  assert.equal((await httpCall("projects")).total, 8);
  assert.equal((await search("第一轮")).length, 7);
  assert.deepEqual((await directory(extra.route, "回执 1")).map(row => row.text), ["第一轮", "本地回执 1"]);
  console.log("Nested, earlier, first-turn and through forks OK");
}

try {
  await probe();
} catch (error) {
  console.error(logs.replaceAll(token, "[redacted]").slice(-1100));
  throw error;
} finally {
  childGate.resolve();
  for (const child of children) {
    if (child.exitCode !== null || child.signalCode !== null) continue;
    child.kill("SIGTERM");
    const timer = setTimeout(() => child.kill("SIGKILL"), 3500);
    await new Promise(resolve => child.once("exit", resolve));
    clearTimeout(timer);
  }
  mock.closeAllConnections();
  await new Promise(resolve => mock.close(resolve));
  fs.rmSync(work, { recursive: true, force: true, maxRetries: 3 });
}
