import { nativeItem } from "./codex-items.js";
import { turnWindow } from "./codex-history-index.js";
import { isInternalThread } from "./thread-hierarchy.js";

class InvalidCodexPage extends Error {}

// Never pass a mobile turn ID as an app-server cursor. Cached conversations
// keep using turn IDs across server restarts and changes of history source.
export async function* codexPages(client, method, params) {
  const seen = new Set();
  let cursor = null;
  do {
    const page = await client.request(method, { ...params, cursor });
    if (!Array.isArray(page?.data)) throw new InvalidCodexPage("Invalid Codex page for " + method);
    yield page;
    cursor = page.nextCursor;
    if (cursor && seen.has(cursor)) throw new InvalidCodexPage("Repeated Codex cursor for " + method);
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

function validSearchPage({ nextCursor, data }) {
  return nextCursor == null || (typeof nextCursor === "string" && nextCursor.length > 0 && data.length > 0);
}

// A plan can be absent from both the occurrence index and its turn summary.
// Keep only headers and check ambiguous turns even when the index missed them.
async function matchingTurns(client, thread, search) {
  const turns = new Map();
  const skipped = new Set();
  for await (const page of codexPages(client, "thread/turns/list", {
    threadId: thread.id, limit: 100, sortDirection: "desc", itemsView: "summary", deferImages: true,
  })) {
    if (!validSearchPage(page)) return null;
    for (const turn of page.data) {
      if (typeof turn?.id !== "string" || !turn.id || !turn.status) return null;
      if (turns.has(turn.id)) skipped.delete(turn.id);
      else if (!search.needsItems(thread, turn)) skipped.add(turn.id);
      turns.set(turn.id, { id: turn.id, status: turn.status, startedAt: turn.startedAt });
    }
  }
  if (!skipped.size) return [...turns.values()];
  // Occurrences can repeat within a message. Once paging costs as many RPCs
  // as reading the remaining turns, finish the scan without truncating it.
  let pages = 0;
  for await (const page of codexPages(client, "thread/searchOccurrences", {
    threadId: thread.id, searchTerm: search.term, limit: 100,
  })) {
    if (!validSearchPage(page)) return null;
    for (const row of page.data) {
      if (!turns.has(row?.turnId) || typeof row.itemId !== "string" || !row.itemId) return null;
      skipped.delete(row.turnId);
    }
    pages++;
    if (!skipped.size || page.nextCursor && pages >= skipped.size) return [...turns.values()];
  }
  return [...turns.values()].filter(turn => !skipped.has(turn.id));
}

async function paginatedHistory(client, thread, options) {
  const { before, around, limit = Number.MAX_SAFE_INTEGER, messagesOnly } = options;
  let matches;
  if (messagesOnly && options.search) {
    try { matches = await matchingTurns(client, thread, options.search); }
    catch (error) {
      // Only incompatible peers and malformed pages need the original scan.
      const code = error.status ?? error.error?.code ?? error.code;
      if (!(error instanceof InvalidCodexPage) && ![-32601, -32602].includes(code)) throw error;
    }
  }
  const newest = matches ?? [];
  // Scan only small turn headers to locate a saved anchor. Fetch bodies for
  // the visible window alone, including all steers and tool images.
  let more = false;
  if (!matches) {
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
  }
  // Capture the real tip before slicing at a history anchor. A filtered
  // search result need not contain the latest turn.
  const latestTurnStatus = matches ? undefined : newest[0]?.status;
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
  return { thread, turns: window.turns, latestTurnStatus, hasMoreBefore: more || window.hasMoreBefore };
}

export async function readNativeThread(peer, threadId, options = {}) {
  // Scope cancellation to this search, including every body worker, cursor
  // and compatibility retry. Other reads share the same underlying peer.
  const client = options.checkCurrent ? {
    async request(method, params) {
      options.checkCurrent();
      try { return await peer.request(method, params); }
      finally { options.checkCurrent(); }
    },
  } : peer;
  async function read(includeTurns) {
    const result = await client.request("thread/read", { threadId, includeTurns });
    const thread = result?.thread || result;
    if (thread && isInternalThread(thread)) throw Object.assign(new Error("Internal Codex thread"), { status: 403 });
    if (thread?.id !== threadId) throw Object.assign(new Error("Thread identity changed"), { status: 409 });
    return thread;
  }
  let thread = await read(false);
  if (thread.historyMode === "paginated") {
    try { return await paginatedHistory(client, thread, options); }
    catch (error) {
      if ((error.status ?? error.error?.code ?? error.code) !== -32601) throw error;
    }
  }
  if (!thread.turns?.length) thread = await read(true);
  const { turns = [], ...summary } = thread;
  const page = turnWindow(turns, options);
  page.turns = page.turns.map(turn => {
    const items = (turn.items || []).map(item => nativeItem(item, item.startedAtMs, item.completedAtMs)).filter(Boolean);
    const omitted = (turn.items?.length || 0) - items.length;
    return { ...turn, items, ...(options.compact && omitted ? { omitted } : {}) };
  });
  return { thread: summary, ...page, latestTurnStatus: turns.at(-1)?.status };
}
