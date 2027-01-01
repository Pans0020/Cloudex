import path from "node:path";
import fs from "node:fs";
import { hash } from "node:crypto";
import { config } from "./config.js";
import { recordAgentStates } from "./thread-hierarchy.js";

// These are optional, read-only projections owned by Codex. Only consult them
// for rollouts found by the local scanner. Unknown schemas and stale projections
// fall through to the streaming reader, including during a Codex migration.
function readIndex(file, read) {
  const filename = path.join(config.codexHome, file);
  if (path.resolve(config.codexSessionsDir) !== path.join(config.codexHome, "sessions") || !fs.existsSync(filename)) return null;
  let db;
  try {
    const { DatabaseSync } = process.getBuiltinModule("node:sqlite");
    db = new DatabaseSync(filename, { readOnly: true });
    db.exec("PRAGMA trusted_schema = OFF; BEGIN");
    return read(db);
  } catch {
    return null;
  } finally {
    db?.close();
  }
}

export function indexedSessions(threadId, segmentIds) {
  const threads = readIndex("state_5.sqlite", db => {
    const columns = new Set(db.prepare("PRAGMA table_info(threads)").all().map(row => row.name));
    const rows = db.prepare(`
    SELECT t.id, t.rollout_path, t.cwd, t.source, t.thread_source, t.created_at_ms, t.updated_at_ms,
      t.recency_at_ms, t.name, substr(coalesce(nullif(t.preview, ''), t.title), 1, 180) AS preview,
      t.history_mode, t.model, t.model_provider, t.reasoning_effort, t.cli_version, t.is_pinned, t.tokens_used,
      ${columns.has("attached_thread_parent_id") ? "t.attached_thread_parent_id" : "NULL AS attached_thread_parent_id"},
      ${columns.has("archived") ? "t.archived" : "NULL AS archived"},
      t.agent_nickname, t.agent_role, t.agent_path, e.parent_thread_id
    FROM threads t LEFT JOIN thread_spawn_edges e ON e.child_thread_id = t.id
    WHERE t.history_mode = 'paginated' ${threadId ? "AND t.id = ?" : ""}
    `).all(...(threadId ? [threadId] : []));
    const threads = new Map(rows.map(row => [row.id, row]));
    const parent = threadId && db.prepare("SELECT parent_thread_id FROM thread_spawn_edges WHERE child_thread_id = ?");
    for (const row of rows) {
      if (!row.parent_thread_id) continue;
      const seen = new Set([row.id]);
      let ancestor = row.parent_thread_id;
      while (ancestor && !seen.has(ancestor)) {
        seen.add(ancestor);
        row.session_id = ancestor;
        ancestor = (parent ? parent.get(ancestor) : threads.get(ancestor))?.parent_thread_id;
      }
    }
    return threads;
  });
  if (!threads?.size) return null;
  const latest = readIndex("thread_history_1.sqlite", db => new Map(db.prepare(`
    SELECT p.thread_id, p.next_rollout_byte_offset, p.items_revision, t.status, t.started_at, t.completed_at
    FROM thread_history_projection_state p LEFT JOIN thread_turns t ON t.rowid = (
      SELECT rowid FROM thread_turns WHERE thread_id = p.thread_id ORDER BY rollout_ordinal DESC LIMIT 1
    )
    ${segmentIds ? `WHERE p.thread_id IN (${segmentIds.map(() => "?").join(",")})` : ""}
  `).all(...(segmentIds || [])).map(row => [row.thread_id, row])));
  // Visibility and ancestry still apply while Codex rebuilds the item index.
  return { threads, latest: latest || new Map() };
}

// Only visible parents need activity lookups. Keep statuses, never tool messages.
const parentStates = new Map();
const activeTurns = new Map();
const decoder = new TextDecoder("utf-8", { fatal: true });

export function clearIndexedHistory() {
  parentStates.clear();
  activeTurns.clear();
}

// Keep only normalized items from two active turns, never raw command output.
// Even an existing row may change or become hidden while a task is running.
function activeItem(row, normalize, previous, next) {
  const start = row.started_at_ms ?? row.created_at_ms ?? row.completed_at_ms;
  const end = row.completed_at_ms;
  next.bytes += 256 + row.json.byteLength;
  if (next.bytes > 16 * 1024 * 1024) return normalize(JSON.parse(decoder.decode(row.json)), start, end);
  const key = hash("sha256", row.json, "base64") + ":" + start + ":" + end;
  const cached = previous?.items[next.items.length];
  const item = cached?.key === key ? cached.item : normalize(JSON.parse(decoder.decode(row.json)), start, end);
  next.items.push({ key, item });
  return item;
}

export function addIndexedAgentStates(threads, segmentsFor) {
  const parents = new Set(threads.map(thread => thread.parentThreadId));
  for (const id of parentStates.keys()) if (!parents.has(id)) parentStates.delete(id);
  const changed = [];
  for (const thread of threads) {
    if (thread._subagentStates || !parents.has(thread.id)) continue;
    const cached = parentStates.get(thread.id);
    if (cached && cached.revision === thread.syncRevision) thread._subagentStates = cached.states;
    else changed.push(thread);
  }
  if (!changed.length) return;
  readIndex("thread_history_1.sqlite", db => {
    const bySegment = new Map();
    for (const thread of changed) {
      thread._subagentStates = Object.create(null);
      for (const id of segmentsFor(thread.id)) bySegment.set(id, thread._subagentStates);
    }
    const query = db.prepare(`
      SELECT thread_id, item_json, coalesce(completed_at_ms, created_at_ms, started_at_ms) AS updated_at
      FROM thread_items WHERE thread_id IN (SELECT value FROM json_each(?))
        AND item_type IN ('subAgentActivity', 'collabAgentToolCall') AND json_valid(item_json)
      ORDER BY updated_at, rollout_ordinal`);
    for (const row of query.iterate(JSON.stringify([...bySegment.keys()]))) {
      recordAgentStates(bySegment.get(row.thread_id), JSON.parse(row.item_json), row.updated_at / 1000, config.activeStaleSeconds);
    }
    for (const thread of changed) {
      parentStates.set(thread.id, { revision: thread.syncRevision, states: thread._subagentStates });
    }
  });
}

export function turnWindow(turns, { before, around, limit = Number.MAX_SAFE_INTEGER }) {
  const aroundIndex = around ? turns.findIndex(turn => turn.id === around) : -1;
  const beforeIndex = before ? turns.findIndex(turn => turn.id === before) : turns.length;
  if (beforeIndex < 0) {
    throw Object.assign(new Error("History cursor expired. Refresh the conversation."), { status: 409 });
  }
  let end = beforeIndex;
  let start = Math.max(0, end - limit);
  if (aroundIndex >= 0) {
    start = Math.max(0, aroundIndex - Math.floor((limit - 1) / 2));
    end = Math.min(turns.length, start + limit);
    start = Math.max(0, end - limit);
  }
  return { turns: turns.slice(start, end), hasMoreBefore: start > 0 };
}

export function indexedTurns(segments, options, normalize) {
  return readIndex("thread_history_1.sqlite", db => {
    const projection = db.prepare("SELECT next_rollout_byte_offset FROM thread_history_projection_state WHERE thread_id = ?");
    const columns = `
      SELECT thread_id, turn_id AS id, status, started_at AS startedAt, completed_at AS completedAt,
        duration_ms AS durationMs, error_json FROM thread_turns WHERE thread_id = ?`;
    const metadata = db.prepare(columns + " ORDER BY rollout_ordinal");
    // On current schemas one covering-index lookup per closed turn detects
    // late updates outside this page. Never scan the omitted item bodies.
    const revisedTurns = [];
    const revisionQuery = !options.messagesOnly && db.prepare(
      "SELECT 1 FROM sqlite_schema WHERE type='index' AND name='idx_thread_items_by_turn_updated_page'"
    ).get() && db.prepare(`SELECT turn_id,
      (SELECT max(updated_at_ordinal) FROM thread_items i
       WHERE i.thread_id=t.thread_id AND i.turn_id=t.turn_id) AS revised
      FROM thread_turns t WHERE thread_id=? AND rollout_end_ordinal IS NOT NULL
      AND revised > rollout_end_ordinal ORDER BY rollout_ordinal`);
    const turns = [];
    for (const { id, size, endByte, endOrdinal } of segments) {
      const row = projection.get(id);
      if (!row || (size !== null && row.next_rollout_byte_offset !== size)) return null;
      if (!endOrdinal) {
        turns.push(...metadata.all(id));
        if (revisionQuery) revisedTurns.push(...revisionQuery.all(id));
        continue;
      }
      // A fork starts before or just after a turn. Verify both coordinates
      // in the same snapshot. Unfamiliar schemas fall back to bounded JSONL.
      const cut = db.prepare(`SELECT 1 FROM thread_turns WHERE thread_id = ? AND (
        (rollout_ordinal = ? AND rollout_byte_offset = ?) OR
        (rollout_end_ordinal = ? AND rollout_end_byte_offset = ?)) LIMIT 1`);
      if (row.next_rollout_byte_offset < endByte || !cut.get(id, endOrdinal, endByte, endOrdinal - 1, endByte)) return null;
      // A next-turn anchor alone does not prove every preceding turn
      // has already reached the projection. Never silently skip a partial row.
      const incomplete = db.prepare(`SELECT 1 FROM thread_turns WHERE thread_id=? AND rollout_ordinal < ?
        AND (rollout_end_ordinal IS NULL OR rollout_end_byte_offset IS NULL OR rollout_end_ordinal >= ?
          OR rollout_end_byte_offset > ? OR status = 'inProgress') LIMIT 1`);
      if (incomplete.get(id, endOrdinal, endOrdinal, endByte)) return null;
      // A late tool result can revise an otherwise completed earlier turn.
      // Its current projection cannot stand in for the historic prefix.
      const revised = db.prepare(`SELECT 1 FROM thread_turns t JOIN thread_items i
        ON i.thread_id=t.thread_id AND i.turn_id=t.turn_id
        WHERE t.thread_id=? AND t.rollout_end_ordinal < ?
        AND (i.rollout_ordinal >= ? OR i.updated_at_ordinal >= ?) LIMIT 1`);
      if (revised.get(id, endOrdinal, endOrdinal, endOrdinal)) return null;
      const inherited = db.prepare(columns + ` AND rollout_end_ordinal < ? AND rollout_end_byte_offset <= ?
        ORDER BY rollout_ordinal`).all(id, endOrdinal, endByte);
      if (!inherited.length || inherited.at(-1).status === "inProgress") return null;
      turns.push(...inherited);
    }
    if (!turns.length || new Set(turns.map(t => t.id)).size !== turns.length) return null;
    const page = turnWindow(turns, options);
    if (revisedTurns.length) page.visibilityRevision = hash("sha256", JSON.stringify(revisedTurns), "base64url");
    // Return all user messages (including steers), plans, answers and image
    // sources. A compact page never materializes command output or full diffs.
    const items = db.prepare(`
      SELECT created_at_ms, started_at_ms, completed_at_ms, item_type,
        CASE WHEN ? = 'active' THEN CAST(item_json AS BLOB)
          WHEN ? = 'full' OR item_type IN ('userMessage','agentMessage','plan')
          OR (? = 'compact' AND item_type IN ('imageGeneration','imageView','mcpToolCall','dynamicToolCall','reasoning'))
          OR (? AND item_type = 'fileChange')
          OR (? = 'compact' AND item_type IN ('commandExecution','fileChange') AND
            (json_extract(item_json, '$.status') IN ('declined','failed') OR coalesce(json_extract(item_json, '$.exitCode'), 0) != 0))
          THEN item_json END AS json
      FROM thread_items WHERE thread_id = ? AND turn_id = ? ORDER BY rollout_ordinal
    `);
    page.turns = page.turns.map(({ thread_id, error_json, ...turn }) => {
      const view = options.messagesOnly ? "messages" : !options.compact ? "full"
        : turn.status === "inProgress" ? "active" : "compact";
      const parsed = [];
      const cached = activeTurns.get(thread_id);
      const previous = cached?.id === turn.id ? cached : null;
      const next = view === "active" ? { id: turn.id, items: [], bytes: 0 } : null;
      let omitted = 0;
      let compressed = false;
      for (const row of items.iterate(view, view, view, options.includeChanges ? 1 : 0, view, thread_id, turn.id)) {
        if (row.item_type === "contextCompaction") compressed = true;
        if (!row.json) {
          if (["contextCompaction", "commandExecution", "fileChange", "collabAgentToolCall", "webSearch", "sleep"].includes(row.item_type)) omitted++;
          continue;
        }
        const item = next ? activeItem(row, normalize, previous, next)
          : normalize(JSON.parse(row.json), row.started_at_ms ?? row.created_at_ms ?? row.completed_at_ms, row.completed_at_ms);
        if (item) parsed.push(item);
      }
      if (next || (view === "compact" && previous)) {
        activeTurns.delete(thread_id);
        if (next?.items.length) activeTurns.set(thread_id, next);
        if (activeTurns.size > 2) activeTurns.delete(activeTurns.keys().next().value);
      }
      return { ...turn, error: error_json ? JSON.parse(error_json) : null, items: parsed,
        ...(compressed ? { compressed } : {}), ...(view === "compact" ? { omitted } : {}) };
    });
    return page;
  });
}
