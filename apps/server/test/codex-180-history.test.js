import test, { after } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import * as zlib from "node:zlib";
import { EventEmitter } from "node:events";

const home = await fs.mkdtemp(path.join(os.tmpdir(), "cloudex-180-"));
const sessions = path.join(home, "sessions");
await fs.mkdir(sessions);
after(() => fs.rm(home, { recursive: true, force: true }));
Object.assign(process.env, { CODEX_HOME: home, CODEX_SESSIONS_DIR: sessions, CLOUDEX_STATE_DIR: home,
  CLOUDEX_AGENT_PROVIDER: "codex", CLOUDEX_HISTORY_SOURCE: "cli-local", AUTH_TOKEN: "isolated" });
const { listCliThreads, readCliThreadById, findSessionFiles, threadIdFromPath, isContinuationPath } = await import("../src/cli-sessions.js");
const { handle } = await import("../src/server.js");
const { clearIndexedHistory, indexedTurns } = await import("../src/codex-history-index.js");
const { nativeItem } = await import("../src/codex-items.js");
const id = "11111111-1111-4111-8111-111111111111";
const continuation = "22222222-2222-4222-8222-222222222222";
const child = "33333333-3333-4333-8333-333333333333";
const base = path.join(sessions, "rollout-2026-12-30-" + id + ".jsonl");
const latest = path.join(sessions, "rollout-2026-12-30-" + id + "_" + continuation + ".jsonl");
const line = (type, payload) => JSON.stringify({ type, timestamp: new Date().toISOString(), payload }) + "\n";
const event = (type, turn_id, fields) => line("event_msg", { type, turn_id, ...fields });
const request = async route => {
  const res = new EventEmitter();
  let data;
  res.writeHead = status => assert.equal(status, 200);
  res.end = value => { data = JSON.parse(value); };
  await handle({ method: "GET", headers: { authorization: "Bearer isolated" } }, res, new URL("http://localhost/api/" + route));
  return data;
};
const unsupported = !zlib.zstdCompressSync;

test("zstd archives, rotating copies and plain continuations share one ordered, appendable history", { skip: unsupported }, async () => {
  const old = line("session_meta", { id, cwd: "/project" })
    + event("task_started", "a") + event("user_message", "a", { message: "中文🙂".repeat(100000) })
    + event("task_complete", "a");
  await fs.writeFile(base + ".zst", zlib.zstdCompressSync(Buffer.from(old)));
  await fs.writeFile(base, old);
  assert.deepEqual(await findSessionFiles(), [base]);
  await fs.unlink(base);
  await fs.writeFile(latest, event("task_started", "b") + event("user_message", "b", { message: "new" }));
  assert.equal(threadIdFromPath(latest + ".zst"), id);
  assert.equal(isContinuationPath(latest + ".zst"), true);
  assert.equal((await listCliThreads())[0].status.type, "active");
  const detail = await readCliThreadById(id);
  assert.deepEqual(detail.turns.map(t => t.id), ["a", "b"]);
  assert.equal(detail.turns[0].items[0].content[0].text, "中文🙂".repeat(100000));
  await fs.appendFile(latest, event("task_complete", "b").trimEnd());
  assert.equal((await readCliThreadById(id)).turns.at(-1).status, "completed");
  await fs.writeFile(base + ".zst", zlib.zstdCompressSync(Buffer.from(old.replace("中文", "edited"))));
  assert.ok((await readCliThreadById(id)).thread.preview.startsWith("edited"));
});

function createIndexes() {
  const { DatabaseSync } = process.getBuiltinModule("node:sqlite");
  const state = new DatabaseSync(path.join(home, "state_5.sqlite"));
  const history = new DatabaseSync(path.join(home, "thread_history_1.sqlite"));
  state.exec(`
    CREATE TABLE threads(id, rollout_path, cwd, source, thread_source, created_at_ms, updated_at_ms, recency_at_ms,
      name, preview, title, history_mode, model, model_provider, reasoning_effort, cli_version, is_pinned, tokens_used,
      agent_nickname, agent_role, agent_path);
    CREATE TABLE thread_spawn_edges(parent_thread_id,child_thread_id);
  `);
  history.exec(`
    CREATE TABLE thread_history_projection_state(thread_id, next_rollout_byte_offset, items_revision);
    CREATE TABLE thread_turns(thread_id, turn_id, status, started_at, completed_at, duration_ms, error_json, rollout_ordinal);
    CREATE TABLE thread_items(thread_id, turn_id, item_type, item_json, created_at_ms, started_at_ms, completed_at_ms, rollout_ordinal);
  `);
  return { state, history };
}

test("0.180 paginated history uses the continuation ID, keeps hidden children and falls back when behind", { skip: unsupported }, async t => {
  const childFile = path.join(sessions, "rollout-2026-12-31-" + child + ".jsonl");
  await fs.writeFile(base + ".zst", zlib.zstdCompressSync(Buffer.from(line("session_meta", { id, cwd: "/project" }))));
  await fs.writeFile(latest, event("task_complete", "b"));
  await fs.writeFile(childFile + ".zst", zlib.zstdCompressSync(Buffer.from("")));
  const { state, history } = createIndexes();
  try {
    const now = Date.now();
    const row = state.prepare(`INSERT INTO threads VALUES (?, ?, '/project', 'vscode', ?, ?, ?, ?, NULL, ?, NULL, 'paginated',
      'fixture-model', 'openai', 'persistent', '0.180.0', 0, 123, ?, NULL, NULL)`);
    row.run(id, latest, "user", now, now, now, "indexed", null);
    row.run(child, childFile, "subagent", now, now, now, "", "Scout");
    state.prepare("INSERT INTO thread_spawn_edges VALUES (?, ?)").run(id, child);
    const writeItem = history.prepare("INSERT INTO thread_items VALUES (?,?,?,?,?,NULL,NULL,?)");
    for (const [segment, turn, size] of [[id, "a", 88], [continuation, "b", (await fs.stat(latest)).size], [child, "c", 55]]) {
      history.prepare("INSERT INTO thread_history_projection_state VALUES (?, ?, 'r1')").run(segment, size);
      history.prepare("INSERT INTO thread_turns VALUES (?, ?, 'completed', 100, 101, 1000, NULL, 1)").run(segment, turn);
      const items = [
        { type: "userMessage", clientId: "client", content: [{ type: "text", text: "question" }] },
        { type: "commandExecution", command: "rg hello", exitCode: 0, aggregatedOutput: "NEVER_SEND".repeat(50000) },
        { type: "reasoning", summary: [], content: ["private"] },
        { type: "subAgentActivity", kind: "completed", agentThreadId: child },
        { type: "userMessage", content: [{ type: "text", text: "steered" }] },
        { type: "agentMessage", phase: "final_answer", text: "done" },
      ];
      items.forEach((item, i) => writeItem.run(segment, turn, item.type, JSON.stringify({ ...item, id: turn + i }), 100005 + i, i));
    }
    const projects = await request("projects");
    assert.equal(projects.total, 1);
    const main = projects.data[0].threads[0];
    assert.equal(main.preview, "indexed");
    assert.equal(main.reasoningEffort, "persistent");
    assert.equal(main.subagents.length, 1);
    assert.equal(main.subagents[0].canAcceptDirectInput, false);
    assert.equal(main.subagents[0].agentStatus, "completed");
    const compact = await request("threads/" + id + "?view=compact&limit=1");
    assert.equal(compact.nextBefore, "b");
    assert.equal(compact.turns[0].processItemCount, 1);
    assert.deepEqual(compact.turns[0].items.map(i => i.type), ["userMessage", "userMessage", "agentMessage"]);
    assert.equal(compact.turns[0].items[0].clientId, "client");
    assert.equal(compact.turns[0].items[0].createdAt, 100.005);
    const older = await request("threads/" + id + "?view=compact&limit=1&before=b");
    assert.equal(older.turns[0].id, "a");
    assert.equal(older.hasMoreBefore, false);
    const detail = await request("threads/" + id + "/turns/b");
    assert.equal(detail.turn.items.length, 4);
    assert.equal(detail.turn.items[1].activity, "explored");
    assert.doesNotMatch(JSON.stringify(detail), /NEVER_SEND|private/);
    assert.equal((await request("search/messages?q=steered")).data.length, 2);
    writeItem.run(continuation, "b", "imageGeneration", JSON.stringify({ type: "imageGeneration",
      id: "photo", savedPath: "/output/picture.png", result: "NEVER_SEND" }), 101000, 6);
    const photo = (await request("threads/" + id + "?view=compact&limit=1")).turns[0].items.at(-1);
    assert.equal(photo.id, "photo-images");
    assert.equal(photo.attachments[0].path, "/output/picture.png");
    assert.doesNotMatch(JSON.stringify(photo), /NEVER_SEND/);

    // The parent continuation may get the only terminal event before the child's
    // own projection closes. Unchanged lists should reuse just these states.
    const second = Math.floor(now / 1000) - 2;
    history.prepare("UPDATE thread_turns SET status='inProgress', started_at=?, completed_at=NULL WHERE thread_id=?").run(second, child);
    history.prepare("UPDATE thread_items SET created_at_ms=? WHERE thread_id=? AND item_type='subAgentActivity'")
      .run(second * 1000 + 300, continuation);
    const revise = history.prepare("UPDATE thread_history_projection_state SET items_revision=? WHERE thread_id=?");
    revise.run("r2", continuation);
    revise.run("r2", child);
    const { DatabaseSync } = process.getBuiltinModule("node:sqlite");
    const prepare = DatabaseSync.prototype.prepare;
    let itemQueries = 0;
    t.mock.method(DatabaseSync.prototype, "prepare", function(sql) {
      if (sql.includes("FROM thread_items")) itemQueries++;
      return prepare.call(this, sql);
    });
    const childStatus = async () => (await request("projects")).data[0].threads[0].subagents[0];
    const closed = await childStatus();
    assert.equal(closed.agentStatus, "completed");
    assert.equal(closed.status.type, "idle");
    assert.equal(itemQueries, 1);
    await childStatus();
    assert.equal(itemQueries, 1);
    assert.equal((await request("threads/" + child + "?view=compact")).thread.agentStatus, "completed");
    history.prepare("UPDATE thread_turns SET started_at=? WHERE thread_id=?").run(second + 1, child);
    revise.run("r3", child);
    assert.equal((await request("threads/" + child + "?view=compact")).thread.agentStatus, "active");
    assert.equal((await childStatus()).agentStatus, "active");
    t.mock.restoreAll();
    await t.test("a growing turn reuses exact rows, honors removals and drops cached rows on account change", () => {
      const segment = [{ id: child, size: null }];
      const convert = t.mock.fn(nativeItem);
      const read = () => indexedTurns(segment, { compact: true }, convert).turns[0].items;
      clearIndexedHistory();
      const initial = read();
      assert.equal(convert.mock.callCount(), 6);
      assert.deepEqual(read(), initial);
      assert.equal(convert.mock.callCount(), 6);
      writeItem.run(child, "c", "agentMessage", JSON.stringify({ type: "agentMessage", id: "more", text: "更多" }), 111000, 6);
      assert.equal(read().at(-1).text, "更多");
      assert.equal(convert.mock.callCount(), 7);
      history.prepare("UPDATE thread_items SET completed_at_ms=112000 WHERE thread_id=? AND item_type='commandExecution'").run(child);
      assert.equal(read().find(item => item.type === "commandExecution").duration, "12.0s");
      assert.equal(convert.mock.callCount(), 8);
      const reviseItem = history.prepare("UPDATE thread_items SET item_json=? WHERE thread_id=? AND rollout_ordinal=6");
      reviseItem.run(JSON.stringify({ type: "agentMessage", id: "more", text: "修订" }), child);
      assert.equal(read().at(-1).text, "修订");
      reviseItem.run(JSON.stringify({ type: "agentMessage", id: "more", text: "修订", moderation: { moderated: true } }), child);
      assert.deepEqual(read().map(item => item.id), initial.map(item => item.id));
      history.prepare("DELETE FROM thread_items WHERE thread_id=? AND rollout_ordinal=1").run(child);
      const filtered = read();
      assert.deepEqual(filtered.map(item => item.id), initial.filter(i => i.type !== "commandExecution").map(i => i.id));
      clearIndexedHistory();
      convert.mock.resetCalls();
      assert.deepEqual(read(), filtered);
      assert.equal(convert.mock.callCount(), 6);
    });
    await fs.appendFile(latest, "\n" + event("task_started", "new"));
    assert.equal((await readCliThreadById(id)).turns.at(-1).id, "new");
    history.exec("DROP TABLE thread_turns");
    assert.equal((await readCliThreadById(id)).turns.at(-1).id, "new");
  } finally { state.close(); history.close(); }
});
