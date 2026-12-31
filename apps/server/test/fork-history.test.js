import test, { after } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import * as zlib from "node:zlib";
import { randomUUID } from "node:crypto";

const home = await fs.mkdtemp(path.join(os.tmpdir(), "cloudex-fork-"));
const sessions = path.join(home, "sessions");
const archived = path.join(home, "archived_sessions");
await Promise.all([sessions, archived].map(dir => fs.mkdir(dir)));
after(() => fs.rm(home, { recursive: true, force: true }));
Object.assign(process.env, { CODEX_HOME: home, CODEX_SESSIONS_DIR: sessions, CODEX_ARCHIVED_SESSIONS_DIR: archived,
  CLOUDEX_STATE_DIR: home, CLOUDEX_AGENT_PROVIDER: "codex", CLOUDEX_HISTORY_SOURCE: "cli-local" });
const { readCliThread, readCliThreadById, cliMessageReader } = await import("../src/cli-sessions.js");

const file = (id, dir = sessions) => path.join(dir, "rollout-2026-12-31-" + id + ".jsonl");
const line = (type, payload) => JSON.stringify({ type, timestamp: "2026-12-31T10:00:00Z", payload }) + "\n";
const header = (id, forked_from_id, history_base, extra) => line("session_meta", { id, cwd: "/example",
  history_mode: "paginated", forked_from_id, forked_from_ordinal_exclusive: history_base?.end_ordinal_exclusive,
  history_base, ...extra });
const turn = id => ["task_started", "user_message", "task_complete"].map(type =>
  line("event_msg", { type, turn_id: id, message: type === "user_message" ? id : undefined })).join("");
const cut = (thread_id, text, start = 0) => ({
  thread_id, end_ordinal_exclusive: start + text.split("\n").length - 1, end_byte_offset: Buffer.byteLength(text),
});
const ids = page => page.turns.map(t => t.id);

test("0.180 fork pages follow byte-bounded history bases, not the immediate source or later appends", async () => {
  const root = randomUUID(), fork = randomUUID(), nested = randomUUID(), before = randomUUID();
  const first = header(root) + turn("起点🙂");
  const branch = header(fork, root, cut(root, first)) + turn("edited");
  await fs.writeFile(file(root, archived), first + turn("original"));
  await fs.writeFile(file(fork), branch + turn("later"));
  await fs.writeFile(file(nested), header(nested, fork, cut(fork, branch, 4)) + turn("third"));
  // Re-edit an inherited turn. Codex points straight at the older segment.
  await fs.writeFile(file(before), header(before, nested, cut(root, first)) + turn("new second"));
  const detail = await readCliThreadById(nested);
  assert.deepEqual(ids(detail), ["起点🙂", "edited", "third"]);
  assert.equal(detail.thread.forkedFromId, fork);
  assert.equal(detail.thread.canAcceptDirectInput, true);
  assert.equal(detail.thread.parentThreadId, null);
  assert.deepEqual(ids(await readCliThreadById(before)), ["起点🙂", "new second"]);
  assert.deepEqual(ids(await readCliThreadById(root)), ["起点🙂", "original"]);
  const read = await cliMessageReader();
  assert.deepEqual((await read(nested)).map(t => t.id), ids(detail));
  await fs.appendFile(file(root, archived), turn("new in source"));
  assert.deepEqual(ids(await readCliThreadById(nested)), ids(detail));
  if (zlib.zstdCompressSync) {
    const raw = file(root, archived);
    await fs.writeFile(raw + ".zst", zlib.zstdCompressSync(await fs.readFile(raw)));
    await fs.unlink(raw);
    assert.deepEqual(ids(await readCliThreadById(nested)), ids(detail));
  }
});

test("do not import an invalid prefix, a cycle, an internal review or copied agent context", async () => {
  const root = randomUUID(), child = randomUUID();
  const normal = header(root) + turn("old");
  await fs.writeFile(file(root), normal);
  for (const base of [{ ...cut(root, normal), end_byte_offset: 1 }, { ...cut(root, normal), end_ordinal_exclusive: 1 },
    cut(randomUUID(), normal), cut(child, normal), cut("../unexpected", normal)]) {
    await fs.writeFile(file(child), header(child, root, base) + turn("current"));
    assert.deepEqual(ids(await readCliThreadById(child)), ["current"]);
  }
  const internal = header(root, undefined, undefined, { thread_source: "guardian_review" }) + turn("private");
  await fs.writeFile(file(root), internal);
  await fs.writeFile(file(child), header(child, root, cut(root, internal)) + turn("current"));
  assert.deepEqual(ids(await readCliThreadById(child)), ["current"]);
  await fs.writeFile(file(root), normal);
  await fs.writeFile(file(child), header(child, root, cut(root, normal), {
    source: { subagent: { thread_spawn: { parent_thread_id: root } } },
  }) + turn("own"));
  const agent = await readCliThreadById(child);
  assert.equal(agent.thread.canAcceptDirectInput, false);
  assert.deepEqual(ids(agent), ["own"]);
});

test("inherited turns stay within the direct source's snapshot", async () => {
  const root = randomUUID(), edited = randomUUID(), second = randomUUID(), unrelated = randomUUID();
  const first = header(root) + turn("retained");
  const full = first + turn("later");
  const other = header(unrelated) + turn("separate");
  await fs.writeFile(file(root), full);
  await fs.writeFile(file(unrelated), other);
  await fs.writeFile(file(edited), header(edited, root, cut(root, first)) + turn("replacement"));
  for (const point of [cut(root, full), cut(unrelated, other), cut(root, first + turn("later").split("\n").slice(0, 2).join("\n") + "\n")]) {
    await fs.writeFile(file(second), header(second, edited, point) + turn("own"));
    assert.deepEqual(ids(await readCliThreadById(second)), ["own"]);
  }
  const middle = full.slice(0, full.lastIndexOf("\n", full.length - 2) + 1);
  await fs.writeFile(file(second), header(second, root, cut(root, middle)) + turn("own"));
  assert.deepEqual(ids(await readCliThreadById(second)), ["own"]);
});

test("a turn spanning segments stays together with and without continuation metadata", async () => {
  for (const hasHeader of [false, true]) {
    const root = randomUUID(), continuation = randomUUID(), branch = randomUUID();
    const records = turn("spans").trimEnd().split("\n");
    const first = header(root) + records.slice(0, 2).join("\n") + "\n";
    const suffix = (hasHeader ? header(root, undefined, cut(root, first)) : "") + records[2] + "\n" + turn("second");
    const file2 = file(root).replace(".jsonl", "_" + continuation + ".jsonl");
    await fs.writeFile(file(root), first);
    await fs.writeFile(file2, suffix + turn("after"));
    await fs.writeFile(file(branch), header(branch, root, cut(continuation, suffix, 3)) + turn("own"));
    assert.deepEqual(ids(await readCliThreadById(branch)), ["spans", "second", "own"]);
  }
});

test("late hide is respected on the branch without copying revisions, in both details and search", async () => {
  const root = randomUUID(), branch = randomUUID();
  const agent = (text, moderation) => line("event_msg", { type: "item_completed", turn_id: "first",
    item: { id: "reply", type: "AgentMessage", text, phase: "final_answer", moderation } });
  const text = header(root) + turn("first") + agent("Initial");
  await fs.writeFile(file(root), text);
  await fs.writeFile(file(branch), header(branch, root, cut(root, text)) + turn("own"));
  const messages = turns => turns.flatMap(t => t.items).filter(i => i.type === "agentMessage").map(i => i.text);
  assert.deepEqual(messages((await readCliThreadById(branch)).turns), ["Initial"]);
  await fs.appendFile(file(root), agent("Revised"));
  assert.deepEqual(messages((await readCliThreadById(branch)).turns), ["Initial"]);
  await fs.appendFile(file(root), agent("Revised", { display: { mode: "hide" } }));
  const detail = await readCliThreadById(branch);
  assert.deepEqual(ids(detail), ["first", "own"]);
  assert.deepEqual(messages(detail.turns), []);
  assert.deepEqual(messages(await (await cliMessageReader())(branch)), []);
});

test("image moderation applies before first display and after replay, only in the original turn", async () => {
  const root = randomUUID();
  const completed = (turn_id, item) => line("event_msg", { type: "item_completed", turn_id, item });
  const image = { type: "ImageGeneration", id: "gen", saved_path: "/example/first.png" };
  const hide = { display: { mode: "hide" } };
  const text = { type: "AgentMessage", id: "plain-images", text: "Keep this reply" };
  const output = (turn_id, fields) => line("response_item", { type: "function_call_output",
    call_id: "out", id: "unrelated", internal_chat_message_metadata_passthrough: { turn_id }, ...fields });
  const inline = { output: [{ type: "image", mimeType: "image/png", data: "AA==" }] };
  await fs.writeFile(file(root), header(root) + turn("first") +
    completed("first", { ...image, id: "private", moderation: hide }) +
    completed("first", { ...image, id: "private" }) +
    completed("first", { type: "ImageView", id: "pending", moderation: hide }) +
    completed("first", { type: "ImageView", id: "pending", path: "/example/hidden.png" }) +
    completed("first", text) +
    completed("first", { type: "ImageView", id: "plain", moderation: hide }) +
    completed("first", image) + output("first", inline) + turn("second") +
    completed("second", { ...image, saved_path: "/example/second.png", moderation: { moderated: true, display: { mode: "show" } } }) +
    output("second", inline));
  const visible = async () => (await readCliThreadById(root)).turns.map(t =>
    t.items.filter(item => item.type !== "userMessage").map(item => item.id));
  assert.deepEqual(await visible(), [["plain-images", "gen-images", "out-images"], ["gen-images", "out-images"]]);
  await fs.appendFile(file(root), completed("first", { type: "ImageGeneration", id: "gen", moderation: hide }) +
    completed("first", image) + output("first", { moderation: { moderated: true } }) + output("first", inline) +
    line("response_item", { type: "image_view", id: "next", path: "/example/next.png" }));
  assert.deepEqual(await visible(), [["plain-images"], ["gen-images", "out-images", "next-images"]]);
});

test("late image-only restrictions invalidate a fork without inheriting later tool output", async () => {
  const root = randomUUID(), branch = randomUUID();
  const record = (type, payload) => JSON.stringify({ timestamp: "2026-12-31T10:00:00Z", type, payload }) + "\n";
  const mcp = fields => record("event_msg", { type: "item_completed", turn_id: "before",
    item: { type: "McpToolCall", id: "mcp", server: "srv", tool: "tool", ...fields } });
  const result = fields => record("response_item", { type: "function_call_output", call_id: "response", ...fields });
  const content = [{ type: "image", mimeType: "image/png", data: "AA==" }];
  const upload = record("event_msg", { type: "item_completed", turn_id: "before", item: {
    type: "UserMessage", id: "upload-images", content: [{ type: "local_image", path: "/example/keep.png" }],
  } });
  const prefix = header(root) + turn("before") + upload + mcp({ result: { content } }) + result({ output: content });
  await fs.writeFile(file(root), prefix);
  await fs.writeFile(file(branch), header(branch, root, cut(root, prefix)) + turn("own"));
  const initial = await readCliThreadById(branch);
  const images = turns => turns.flatMap(t => t.items).filter(i => i.type === "imageArtifact").map(i => i.id);
  assert.deepEqual(images(initial.turns), ["mcp-images", "response-images"]);
  const moderation = { display: { mode: "hide" } };
  await fs.appendFile(file(root), mcp({ moderation }) + result({ output: "x".repeat(300 * 1024), moderation }) +
    record("response_item", { type: "image_view", id: "upload", moderation }) +
    record("response_item", { type: "image_view", id: "later", path: "/example/later.png" }));
  const detail = await readCliThreadById(branch);
  assert.deepEqual(images(detail.turns), []);
  assert.equal(detail.turns[0].items.find(i => i.id === "upload-images").content[0].path, "/example/keep.png");
  assert.deepEqual(detail.historyBase, [...initial.historyBase, ["before", "mcp-images"], ["before", "response-images"]]);
  assert.deepEqual(images(await (await cliMessageReader())(branch)), []);
  assert.equal(detail.visibilityRevision, undefined);
  const source = await readCliThreadById(root);
  assert.deepEqual(images(source.turns), ["later-images"]);
  assert.ok(source.visibilityRevision);
});

test("JSONL visibility revisions track local restrictions independently of ordinary output and inherited history", async () => {
  const root = randomUUID(), branch = randomUUID();
  const prefix = header(root) + turn("inherited");
  await fs.writeFile(file(root), prefix);
  const completed = item => line("event_msg", { type: "item_completed", turn_id: "own", item });
  const reply = { type: "AgentMessage", id: "answer", text: "sensitive text" };
  const image = { type: "ImageView", id: "photo", path: "/example/private.png" };
  const hide = item => completed({ ...item, moderation: { display: { mode: "hide" } } });
  const local = header(branch, root, cut(root, prefix)) + turn("own") + completed(reply) + completed(image);
  await fs.writeFile(file(branch), local);
  const revision = async () => (await readCliThreadById(branch)).visibilityRevision;
  assert.equal(await revision(), undefined);
  await fs.appendFile(file(branch), line("response_item", {
    type: "function_call_output", call_id: "plain", output: "tool text", moderation: { moderated: true },
  }));
  assert.equal(await revision(), undefined);
  await fs.appendFile(file(branch), turn("later") + hide(reply));
  const first = await revision();
  assert.match(first, /^[a-zA-Z0-9_-]{43}$/);
  await fs.appendFile(file(branch), turn("more") + hide(reply));
  assert.equal(await revision(), first);
  await fs.appendFile(file(branch), hide(image));
  const both = await revision();
  assert.ok(both && both !== first);
  await fs.writeFile(file(branch), local + hide(image) + hide(reply));
  assert.equal(await revision(), both);
  await fs.writeFile(file(branch), local);
  assert.equal(await revision(), undefined);
});

test("four closed ancestors reuse filtered turns and recheck continuations beyond the cut", async t => {
  const ancestors = Array.from({ length: 4 }, () => randomUUID());
  const leaf = randomUUID(), root = ancestors[0];
  const image = mode => line("event_msg", { type: "item_completed", turn_id: "a0",
    item: { type: "ImageView", id: "view", path: "/example/one.png", moderation: { display: { mode } } } });
  let base;
  for (const [i, id] of ancestors.entries()) {
    const prefix = header(id, ancestors[i - 1], base) + turn("a" + i) + (i === 0 ? image("show") :
      line("event_msg", { type: "agent_message", turn_id: "a" + i, message: "answer " + i }));
    await fs.writeFile(file(id), prefix + line("response_item", {
      type: "function_call_output", call_id: "tool", output: "x".repeat(96 * 1024),
    }));
    base = cut(id, prefix, base?.end_ordinal_exclusive);
  }
  await fs.writeFile(file(leaf), header(leaf, ancestors.at(-1), base) + turn("own"));
  const sources = new Set(ancestors.map(id => file(id)));
  const open = fs.open;
  let opened = 0;
  t.mock.method(fs, "open", async (path, ...args) => {
    if (sources.has(path)) opened++;
    return open(path, ...args);
  });
  const read = () => readCliThreadById(leaf);
  const initial = await read();
  assert.deepEqual(ids(initial), ["a0", "a1", "a2", "a3", "own"]);
  const hasImage = detail => detail.turns[0].items.some(i => i.id === "view-images");
  assert.ok(hasImage(initial));
  opened = 0;
  assert.ok(hasImage(await read()));
  assert.equal(opened, 0);
  const suffix = file(root).replace(".jsonl", "_" + randomUUID() + ".jsonl");
  sources.add(suffix);
  await fs.writeFile(suffix, image("hide"));
  const hidden = await read();
  assert.equal(hasImage(hidden), false);
  assert.deepEqual(hidden.historyBase, [...initial.historyBase, ["a0", "view-images"]]);
  // Evict every ancestor from the four detail slots.
  for (let i = 0; i < 4; i++) {
    const id = randomUUID();
    await fs.writeFile(file(id), header(id) + turn("other"));
    await readCliThread(file(id));
  }
  opened = 0;
  const repeated = await read();
  assert.equal(hasImage(repeated), false);
  assert.deepEqual(repeated.historyBase, hidden.historyBase);
  assert.equal(opened, 0);
  await fs.writeFile(suffix, image("show"));
  assert.ok(hasImage(await read()));
  await fs.appendFile(suffix, image("hide"));
  assert.equal(hasImage(await read()), false);
  await fs.unlink(suffix);
  assert.ok(hasImage(await read()));
});

test("reopening a stable branch does not re-read its large inherited tool output", async t => {
  const root = randomUUID(), branch = randomUUID();
  const prefix = header(root) + turn("before") + line("response_item", {
    type: "function_call_output", call_id: "tool", output: "x".repeat(1024 * 1024),
  });
  await fs.writeFile(file(root), prefix);
  await fs.writeFile(file(branch), header(branch, root, cut(root, prefix)) + turn("own"));
  let bytes = 0;
  const open = fs.open;
  t.mock.method(fs, "open", async (path, ...args) => {
    const handle = await open(path, ...args);
    if (path === file(root)) {
      const read = handle.read.bind(handle);
      handle.read = async (...args) => {
        const result = await read(...args);
        bytes += result.bytesRead;
        return result;
      };
    }
    return handle;
  });
  assert.deepEqual(ids(await readCliThreadById(branch)), ["before", "own"]);
  bytes = 0;
  assert.deepEqual(ids(await readCliThreadById(branch)), ["before", "own"]);
  assert.ok(bytes < 65536, "warm read transferred " + bytes + " bytes");
});

test("projected forks page across the cut and never import subsequently revised items", async () => {
  const { DatabaseSync } = process.getBuiltinModule("node:sqlite");
  const root = randomUUID(), fork = randomUUID();
  const first = header(root) + turn("first");
  const beforeCut = first + turn("second");
  const prefix = cut(root, beforeCut);
  const base = beforeCut + turn("ignored");
  const branch = header(fork, root, prefix) + turn("own");
  await fs.writeFile(file(root), base);
  await fs.writeFile(file(fork), branch);
  const db = new DatabaseSync(path.join(home, "thread_history_1.sqlite"));
  const state = new DatabaseSync(path.join(home, "state_5.sqlite"));
  try {
    state.exec("CREATE TABLE threads(id,rollout_path,cwd,source,thread_source,created_at_ms,updated_at_ms,recency_at_ms," +
      "name,preview,title,history_mode,model,model_provider,reasoning_effort,cli_version,is_pinned,tokens_used,agent_nickname,agent_role,agent_path);" +
      "CREATE TABLE thread_spawn_edges(parent_thread_id,child_thread_id)");
    db.exec("CREATE TABLE thread_history_projection_state(thread_id,next_rollout_byte_offset,items_revision);" +
      "CREATE TABLE thread_turns(thread_id,turn_id,status,started_at,completed_at,duration_ms,error_json,rollout_ordinal," +
      "rollout_end_ordinal,rollout_byte_offset,rollout_end_byte_offset);" +
      "CREATE TABLE thread_items(thread_id,turn_id,item_type,item_json,created_at_ms,started_at_ms,completed_at_ms,rollout_ordinal,updated_at_ordinal)");
    for (const [id, text] of [[root, base], [fork, branch]]) {
      state.prepare("INSERT INTO threads(id,rollout_path,cwd,source,history_mode,name) VALUES(?,?,'/example','vscode','paginated','test')")
        .run(id, file(id));
      db.prepare("INSERT INTO thread_history_projection_state VALUES(?,?,'r')").run(id, Buffer.byteLength(text));
    }
    const byte = prefix.end_byte_offset;
    for (const [thread, id, ordinal, start, end] of [[root, "first", 1, 20, Buffer.byteLength(first)],
      [root, "second", 4, Buffer.byteLength(first), byte], [root, "ignored", 7, byte, Buffer.byteLength(base)],
      [fork, "own", 8, 20, Buffer.byteLength(branch)]]) {
      db.prepare("INSERT INTO thread_turns VALUES(?,?,'completed',1,2,1000,NULL,?,?,?,?)").run(thread, id, ordinal, ordinal + 2, start, end);
      db.prepare("INSERT INTO thread_items VALUES(?,?,'userMessage',?,1000,NULL,NULL,?,?)").run(thread, id,
        JSON.stringify({ type: "userMessage", id: "projected-" + id, content: [{ type: "text", text: id }] }), ordinal + 1, ordinal + 1);
    }
    db.exec("CREATE INDEX idx_thread_items_by_turn_updated_page ON thread_items(thread_id,turn_id,updated_at_ordinal)");
    const rootPage = () => readCliThreadById(root, { limit: 1, compact: true });
    const latest = await rootPage();
    assert.deepEqual(ids(latest), ["ignored"]);
    assert.equal(latest.visibilityRevision, undefined);
    const page = await readCliThreadById(fork, { limit: 1 });
    assert.equal(page.hasMoreBefore, true);
    assert.deepEqual(ids(page), ["own"]);
    const older = await readCliThreadById(fork, { limit: 2, before: "own" });
    assert.equal(older.hasMoreBefore, false);
    assert.deepEqual(older.turns.map(turn => turn.items[0].id), ["projected-first", "projected-second"]);
    const changeEnd = db.prepare("UPDATE thread_turns SET rollout_end_ordinal=?,rollout_end_byte_offset=? WHERE turn_id='second'");
    for (const end of [[null, byte], [8, byte], [6, null], [6, byte + 1]]) {
      changeEnd.run(...end);
      const fallback = await readCliThreadById(fork);
      assert.deepEqual(ids(fallback), ["first", "second", "own"]);
      assert.equal(fallback.turns[1].items[0].content[0].text, "second");
    }
    changeEnd.run(6, byte);
    db.prepare("UPDATE thread_items SET item_json=?, updated_at_ordinal=8 WHERE turn_id='first'").run(
      JSON.stringify({ type: "userMessage", id: "changed", content: [{ type: "text", text: "too late" }] }));
    const revised = await rootPage();
    assert.deepEqual(revised.turns, latest.turns);
    assert.ok(revised.visibilityRevision);
    db.exec("UPDATE thread_items SET updated_at_ordinal=9 WHERE turn_id='first'");
    const later = await rootPage();
    assert.notEqual(later.visibilityRevision, revised.visibilityRevision);
    db.exec("UPDATE thread_items SET updated_at_ordinal=9 WHERE turn_id='ignored'");
    assert.equal((await rootPage()).visibilityRevision, later.visibilityRevision);
    const actual = await readCliThreadById(fork);
    assert.deepEqual(ids(actual), ["first", "second", "own"]);
    assert.equal(actual.turns[0].items[0].content[0].text, "first");
    db.exec("DELETE FROM thread_history_projection_state");
    assert.deepEqual(ids(await readCliThreadById(fork)), ["first", "second", "own"]);
  } finally { state.close(); db.close(); }
});
