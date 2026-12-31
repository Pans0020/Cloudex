import { nativeItem } from "./codex-items.js";
import { turnWindow } from "./codex-history-index.js";
import { isInternalThread } from "./thread-hierarchy.js";

// Never pass a mobile turn ID as an app-server cursor. Cached conversations
// keep using turn IDs across server restarts and changes of history source.
export async function* codexPages(client, method, params) {
  const seen = new Set();
  let cursor = null;
  do {
    const page = await client.request(method, { ...params, cursor });
    if (!Array.isArray(page?.data)) throw new Error("Invalid Codex page for " + method);
    yield page;
    cursor = page.nextCursor;
    if (cursor && seen.has(cursor)) throw new Error("Repeated Codex cursor for " + method);
    if (cursor) seen.add(cursor);
  } while (cursor);
}

export async function loadNativeItems(client, threadId, turnId) {
  const items = [];
  for await (const page of codexPages(client, "thread/items/list", {
    threadId, turnId, limit: 100, sortDirection: "asc",
    deferOutput: { commandExecution: true, mcpToolCall: true },
  })) {
    for (const row of page.data) {
      if (row.turnId !== turnId) throw new Error("Unexpected turn in Codex history");
      const item = nativeItem(row.item, row.startedAtMs ?? row.item.startedAtMs, row.completedAtMs ?? row.item.completedAtMs);
      if (item) items.push(item);
    }
  }
  return items;
}

async function paginatedHistory(client, thread, options) {
  const { before, around, limit = Number.MAX_SAFE_INTEGER, messagesOnly } = options;
  const newest = [];
  // Scan only small turn headers to locate a saved anchor. Fetch bodies for
  // the visible window alone, including all steers and tool images.
  let more = false;
  for await (const page of codexPages(client, "thread/turns/list", {
    threadId: thread.id, itemsView: "notLoaded", sortDirection: "desc",
    limit: before || around ? 100 : Math.min(limit, 100),
  })) {
    newest.push(...page.data);
    more = Boolean(page.nextCursor);
    const anchor = around || before;
    const index = anchor ? newest.findIndex(t => t.id === anchor) : 0;
    if (index >= 0 && newest.length - index >= limit + (before ? 1 : 0)) break;
  }
  const window = turnWindow(newest.reverse(), options);
  let next = 0;
  await Promise.all(Array.from({ length: Math.min(window.turns.length, 3) }, async () => {
    while (next < window.turns.length) {
      const index = next++;
      const { metadata, ...turn } = window.turns[index];
      const items = await loadNativeItems(client, thread.id, turn.id);
      window.turns[index] = { ...turn, itemsView: "full",
        items: messagesOnly ? items.filter(item => ["userMessage", "agentMessage", "plan"].includes(item.type)) : items,
        ...(items.some(item => item.compressed) ? { compressed: true } : {}) };
    }
  }));
  return { thread, turns: window.turns, hasMoreBefore: more || window.hasMoreBefore };
}

export async function readNativeThread(client, threadId, options = {}) {
  const result = await client.request("thread/read", { threadId, includeTurns: false });
  let thread = result.thread || result;
  if (isInternalThread(thread)) throw Object.assign(new Error("Internal Codex thread"), { status: 403 });
  if (thread.historyMode === "paginated") {
    try { return await paginatedHistory(client, thread, options); }
    catch (error) {
      if (error.error?.code !== -32601) throw error;
    }
  }
  if (!thread.turns?.length) {
    const detail = await client.request("thread/read", { threadId, includeTurns: true });
    thread = detail.thread || detail;
    if (isInternalThread(thread)) throw Object.assign(new Error("Internal Codex thread"), { status: 403 });
  }
  const { turns = [], ...summary } = thread;
  const page = turnWindow(turns, options);
  page.turns = page.turns.map(turn => {
    const items = (turn.items || []).map(item => nativeItem(item, item.startedAtMs, item.completedAtMs)).filter(Boolean);
    const omitted = (turn.items?.length || 0) - items.length;
    return { ...turn, items, ...(options.compact && omitted ? { omitted } : {}) };
  });
  return { thread: summary, ...page };
}
