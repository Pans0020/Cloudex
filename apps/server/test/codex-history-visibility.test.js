import test, { after } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";

const home = await fs.mkdtemp(path.join(os.tmpdir(), "cloudex-visibility-"));
const sessions = path.join(home, "sessions");
const archive = path.join(home, "archived_sessions");
await Promise.all([fs.mkdir(sessions), fs.mkdir(archive)]);
after(() => fs.rm(home, { recursive: true, force: true }));
Object.assign(process.env, { CODEX_HOME: home, CODEX_SESSIONS_DIR: sessions, CODEX_ARCHIVED_SESSIONS_DIR: archive, CLOUDEX_STATE_DIR: home });
const { listCliThreads, readCliThreadById, cliMessageReader } = await import("../src/cli-sessions.js");
const { indexedSessions } = await import("../src/codex-history-index.js");
const { readNativeThread } = await import("../src/codex-pages.js");
const { nativeItem } = await import("../src/codex-items.js");
const { threadsWithHierarchy } = await import("../src/thread-hierarchy.js");

const id = digit => "aaaaaaaa-aaaa-4aaa-8aaa-00000000000" + digit;
const file = (thread, dir = sessions) => path.join(dir, "rollout-2026-12-30-" + thread + ".jsonl");
const line = (type, payload) => JSON.stringify({ timestamp: new Date().toISOString(), type, payload }) + "\n";
const event = (type, fields = {}) => line("event_msg", { type, turn_id: "turn", ...fields });
const completed = item => event("item_completed", { item, started_at_ms: 1800000000000, completed_at_ms: 1800000000450 });
const hidden = { moderated: true, display: { mode: "hide", version: 1, replacement: { kind: "wellbeingPromptHelpline" } } };

test("legacy and paginated replies honor display policies without returning raw tool or reasoning output", async () => {
  const items = [
    { id: "visible", type: "agentMessage", text: "visible", moderation: { moderated: true, display: { mode: "show" } } },
    { id: "hide", type: "agentMessage", text: "PRIVATE", moderation: hidden },
    { id: "block", type: "agentMessage", text: "PRIVATE", moderation: { moderated: false, display: { mode: "block" } } },
    { id: "cmd", type: "commandExecution", command: "pwd", aggregatedOutput: "PRIVATE" },
    { id: "thought", type: "reasoning", summary: ["summary"], content: ["PRIVATE"] },
  ];
  assert.equal(nativeItem({ ...items[0], moderation: { moderated: true } }), null);
  for (const historyMode of ["legacy", "paginated"]) {
    const client = { request: async (method, params) => {
      if (method === "thread/read") return { thread: { id: "root", historyMode, turns: params.includeTurns ? [{ id: "turn", items }] : [] } };
      if (method === "thread/turns/list") return { data: [{ id: "turn" }] };
      assert.equal(method, "thread/items/list");
      return { data: items.map(item => ({ turnId: "turn", item })) };
    } };
    const detail = await readNativeThread(client, "root", { limit: 1 });
    assert.deepEqual(detail.turns[0].items.map(item => item.id), ["visible", "cmd", "thought"]);
    assert.doesNotMatch(JSON.stringify(detail), /PRIVATE/);
  }
});

test("completed JSONL items replace provisional echoes but retain two identical steers and distinct shell commands", async () => {
  const input = line("response_item", { type: "message", role: "user", content: [{ text: "same" }],
    internal_chat_message_metadata_passthrough: { content_item_kinds: ["user.text"] } });
  const prompt = n => input + completed({ type: "UserMessage", id: "u" + n, client_id: "client" + n, content: [{ type: "text", text: "same" }] });
  const command = n => completed({ type: "CommandExecution", id: "c" + n, command: ["/bin/zsh", "-lc", "pwd"],
    status: "failed", exit_code: 1, aggregated_output: "PRIVATE", stderr: "PRIVATE" });
  const edit = n => completed({ type: "FileChange", id: "f" + n, changes: { "/project/a": { type: "add", content: "line" } } });
  const target = file(id(1));
  await fs.writeFile(target, line("session_meta", { id: id(1), history_mode: "paginated" }) + event("task_started") +
    prompt(1) + prompt(2) + line("response_item", { type: "function_call", name: "exec_command", call_id: "wrapper", arguments: { cmd: "pwd" } }) +
    command(1) + command(2) + edit(1) + edit(2) + completed({ type: "Reasoning", id: "r", summary_text: ["summary"], raw_content: ["PRIVATE"] }) +
    completed({ type: "AgentMessage", id: "a", content: [{ type: "Text", text: "PRIVATE" }], moderation: hidden }) +
    line("response_item", { type: "message", id: "a", role: "assistant", content: [{ text: "PRIVATE" }] }) +
    completed({ type: "AgentMessage", id: "a", content: [{ type: "Text", text: "PRIVATE" }] }) +
    completed({ type: "AgentMessage", id: "ok", content: [{ type: "Text", text: "visible" }] }) +
    event("task_complete", { last_agent_message: "PRIVATE" }));
  const detail = await readCliThreadById(id(1));
  const items = detail.turns[0].items;
  assert.deepEqual(items.map(item => item.id), ["u1", "u2", "c1", "c2", "f1", "f2", "r", "ok"]);
  assert.equal(items[1].clientId, "client2");
  assert.equal(items[2].duration, "450 ms");
  assert.equal(items[2].exitCode, 1);
  assert.equal(items[4].diff[0].additions, 1);
  assert.doesNotMatch(JSON.stringify(detail), /PRIVATE/);
  assert.doesNotMatch(JSON.stringify(await (await cliMessageReader())(id(1))), /PRIVATE/);
});

test("explicit subagent context boundary applies to summary, detail, and subsequent appends", async () => {
  const target = file(id(2));
  await fs.writeFile(target, line("session_meta", { id: id(2), session_id: id(1), parent_thread_id: id(1),
    thread_source: "subagent", subagent_history_start_ordinal: 4 }) +
    line("session_meta", { id: id(1) }) + event("user_message", { turn_id: "parent", message: "PRIVATE" }) +
    event("task_complete", { turn_id: "parent" }) + event("task_started"));
  const detail = await readCliThreadById(id(2));
  assert.deepEqual(detail.turns.map(t => t.id), ["turn"]);
  assert.equal(detail.thread.parentThreadId, id(1));
  assert.equal(detail.thread.canAcceptDirectInput, false);
  assert.doesNotMatch(JSON.stringify(await listCliThreads({ includeSubagents: true })), /PRIVATE/);
  await fs.appendFile(target, event("task_complete", { last_agent_message: "own" }));
  assert.equal((await readCliThreadById(id(2))).turns[0].items[0].text, "own");
});

test("internal and attached threads stay hidden without indexes, while an archived prefix keeps its active continuation", async () => {
  for (const [thread, meta] of [[id(3), { thread_source: "guardian_review" }], [id(4), { attached_to_thread_id: id(1) }]]) {
    await fs.writeFile(file(thread), line("session_meta", { id: thread, ...meta }) + event("user_message", { message: "PRIVATE" }));
    await assert.rejects(readCliThreadById(thread), { status: 403 });
    await assert.rejects(readNativeThread({ request: async () => ({ thread: { attachedToThreadId: id(1) } }) }, thread, {}), { status: 403 });
  }
  await fs.writeFile(file(id(5), archive), line("session_meta", { id: id(5) }) + event("task_complete", { turn_id: "prior" }));
  await fs.writeFile(file(id(5) + "_" + id(6)), event("task_started"));
  const visible = await listCliThreads();
  assert.ok(visible.some(t => t.id === id(5)));
  assert.doesNotMatch(JSON.stringify(visible), /PRIVATE/);
  assert.deepEqual((await readCliThreadById(id(5))).turns.map(t => t.id), ["prior", "turn"]);
});

test("a new rollout cannot appear as a writable root before its first record is complete", async () => {
  const child = id(0);
  const header = line("session_meta", { id: child, parent_thread_id: id(1) });
  await fs.writeFile(file(child), "");
  for (const chunk of ["", header.slice(0, -5)]) {
    await fs.appendFile(file(child), chunk);
    assert.ok(!(await listCliThreads({ includeSubagents: true })).some(thread => thread.id === child));
    await assert.rejects(readCliThreadById(child), { status: 409 });
  }
  await fs.appendFile(file(child), header.slice(-5) + event("task_started"));
  const detail = await readCliThreadById(child);
  assert.equal(detail.thread.parentThreadId, id(1));
  assert.equal(detail.thread.canAcceptDirectInput, false);
  assert.equal(detail.thread.agentStatus, "active");
});

test("single-thread lookup limits both indexes and retains visibility while history is rebuilding", { skip: !process.getBuiltinModule?.("node:sqlite") }, async t => {
  const { DatabaseSync } = process.getBuiltinModule("node:sqlite");
  const state = new DatabaseSync(path.join(home, "state_5.sqlite"));
  const history = new DatabaseSync(path.join(home, "thread_history_1.sqlite"));
  const compressed = file(id(7)) + ".zst";
  try {
    state.exec(`
      CREATE TABLE threads(id, rollout_path, cwd, source, thread_source, created_at_ms, updated_at_ms, recency_at_ms, name,
        preview, title, history_mode, model, model_provider, reasoning_effort, cli_version, is_pinned, tokens_used,
        agent_nickname, agent_role, agent_path, attached_thread_parent_id, archived);
      CREATE TABLE thread_spawn_edges(parent_thread_id, child_thread_id);`);
    history.exec(`
      CREATE TABLE thread_history_projection_state(thread_id, next_rollout_byte_offset, items_revision);
      CREATE TABLE thread_turns(thread_id, turn_id, status, started_at, completed_at, duration_ms, error_json, rollout_ordinal);
      CREATE TABLE thread_items(thread_id, turn_id, item_type, item_json, created_at_ms, started_at_ms, completed_at_ms, rollout_ordinal);`);
    const insert = state.prepare(`INSERT INTO threads(id, rollout_path, history_mode, attached_thread_parent_id)
      VALUES (?, ?, 'paginated', ?)`);
    insert.run(id(7), compressed, null);
    insert.run(id(8), file(id(8)), id(1));
    insert.run(id(9), file(id(9)), null);
    state.prepare("INSERT INTO thread_spawn_edges VALUES (?, ?)").run(id(1), id(7));
    for (const key of [id(7), id(8), id(9)]) {
      history.prepare("INSERT INTO thread_history_projection_state VALUES (?, 1, 2)").run(key);
      history.prepare("INSERT INTO thread_turns VALUES (?, 'turn', 'completed', 1, 2, 1000, NULL, 1)").run(key);
    }
    await fs.writeFile(compressed, "must not decompress");
    await fs.writeFile(file(id(8)), event("user_message", { message: "PRIVATE" }));
    await fs.writeFile(file(id(9)), completed({ type: "UserMessage", id: "current", content: [{ type: "text", text: "new" }] }));
    const lookup = indexedSessions(id(7), [id(7)]);
    assert.deepEqual([...lookup.threads.keys()], [id(7)]);
    assert.deepEqual([...lookup.latest.keys()], [id(7)]);
    const projected = await readCliThreadById(id(7));
    assert.equal(projected.thread.sessionId, id(1));
    assert.equal(projected.turns[0].status, "completed");
    assert.equal((await readCliThreadById(id(9))).turns[0].items[0].id, "current");
    history.exec("DROP TABLE thread_turns");
    await assert.rejects(readCliThreadById(id(8)), { status: 403 });
    assert.deepEqual(await (await cliMessageReader())(id(8)), []);

    await t.test("fallback reads retain indexed ancestry, lifecycle and read-only orphan markers", async () => {
      const child = id(9);
      await fs.writeFile(file(id(1)), line("session_meta", { id: id(1) }));
      await fs.appendFile(file(child), event("task_complete"));
      const check = async (parent, status) => {
        const rows = await listCliThreads({ includeSubagents: true });
        const roots = threadsWithHierarchy(rows);
        assert.ok(!roots.some(thread => thread.id === child));
        const nested = roots.find(thread => thread.id === id(1))?.subagents.find(thread => thread.id === child);
        assert.equal(nested?.id, parent ? child : undefined);
        for (const thread of [rows.find(thread => thread.id === child), (await readCliThreadById(child)).thread]) {
          assert.equal(thread.parentThreadId, parent);
          assert.equal(thread.canAcceptDirectInput, false);
          assert.equal(thread.agentStatus, status);
        }
      };
      state.prepare("INSERT INTO thread_spawn_edges VALUES (?, ?)").run(id(1), child);
      await check(id(1), "completed");
      state.prepare("DELETE FROM thread_spawn_edges WHERE child_thread_id = ?").run(child);
      const source = JSON.stringify({ subAgent: { thread_spawn: { parent_thread_id: id(1) } } });
      state.prepare("UPDATE threads SET source=? WHERE id=?").run(source, child);
      await fs.appendFile(file(child), event("task_started", { turn_id: "next" }));
      await check(id(1), "active");
      state.prepare("UPDATE threads SET source='vscode', thread_source='subagent' WHERE id=?").run(child);
      await fs.appendFile(file(child), event("turn_aborted", { turn_id: "next" }));
      await check(null, "interrupted");
      await fs.writeFile(file(child), line("session_meta", { id: child, thread_source: "guardian_review", parent_thread_id: id(1) }));
      await assert.rejects(readCliThreadById(child), { status: 403 });
    });
  } finally { history.close(); state.close(); }
});
