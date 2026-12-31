import crypto from "node:crypto";

// Keep only fingerprints, never message bodies. A page is always usable
// without this cache, including after a restart or a change of controller.
const pages = new Map();
const blockSize = 16;

export function clearMobileHistory() {
  pages.clear();
}

function digest(items, start, count) {
  return crypto.createHash("sha256").update(JSON.stringify(items.slice(start, start + count))).digest("base64url");
}

export function mobileHistoryPage(page, baseToken) {
  const base = pages.get(baseToken);
  const next = { threadId: page.thread.id, turns: new Map() };
  const retained = Object.create(null);
  const turns = page.turns.map(turn => {
    const items = turn.items;
    const blocks = [];
    const previous = base?.threadId === page.thread.id ? base.turns.get(turn.id) : null;
    let keep = 0;
    for (let start = 0; start < items.length; start += blockSize) {
      const count = Math.min(blockSize, items.length - start);
      const hash = digest(items, start, count);
      if (previous && start === keep && previous.length > start) {
        const length = Math.min(count, previous.length - start);
        const match = length === count ? hash : digest(items, start, length);
        if (match === previous.blocks[blocks.length]) keep += length;
      }
      blocks.push(hash);
    }
    next.turns.set(turn.id, { length: items.length, blocks });
    if (!keep) return turn;
    retained[turn.id] = keep;
    return { ...turn, items: items.slice(keep) };
  });
  const syncToken = crypto.randomUUID();
  pages.set(syncToken, next);
  if (pages.size > 128) pages.delete(pages.keys().next().value);
  return { ...page, turns, syncToken, ...(Object.keys(retained).length ? { baseToken, retained } : {}) };
}
