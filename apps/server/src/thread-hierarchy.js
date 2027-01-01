export function isInternalThread(thread) {
  return Boolean(thread.attachedToThreadId || thread.attached_thread_parent_id
    || (thread.threadSource ?? thread.thread_source) === "guardian_review");
}

// SessionSource is a tagged object in both persisted rollouts and app-server.
// Keep this normalization shared so API and local-history lists agree.
export function threadRelationship(thread) {
  const source = thread.source;
  const subagent = source && typeof source === "object" ? source.subAgent ?? source.subagent : null;
  const spawn = subagent && typeof subagent === "object" ? subagent.thread_spawn ?? subagent.threadSpawn : null;
  const text = (...values) => values.find(value => typeof value === "string" && value.trim())?.trim() || null;
  const parentThreadId = text(thread.parentThreadId, thread.parent_thread_id, spawn?.parent_thread_id, spawn?.parentThreadId);
  const threadSource = text(thread.threadSource, thread.thread_source);
  const isSubagent = Boolean(parentThreadId || subagent != null || /^subagent/i.test(threadSource || "") || /^subagent/i.test(typeof source === "string" ? source : ""));
  return {
    parentThreadId,
    agentNickname: text(thread.agentNickname, thread.agent_nickname, spawn?.agent_nickname, spawn?.agentNickname),
    agentRole: text(thread.agentRole, thread.agent_role, spawn?.agent_role, spawn?.agentRole),
    agentPath: text(thread.agentPath, thread.agent_path, spawn?.agent_path, spawn?.agentPath),
    threadSource: isSubagent ? "subagent" : threadSource,
    source: typeof source === "string" ? source : isSubagent ? "subagent" : text(source?.custom) || "unknown",
    isSubagent,
  };
}

export function agentStatus(value) {
  const type = typeof value === "string" ? value : value?.type;
  return ({ pendingInit: "pending", pending: "pending", running: "active", started: "active", inProgress: "active", active: "active",
    completed: "completed", done: "completed", errored: "failed", failed: "failed", systemError: "failed",
    interrupted: "interrupted", shutdown: "closed", closed: "closed", waiting: "waiting", notFound: "unknown" })[type] || "unknown";
}

export function supersedesAgentState(next, previous) {
  if (!next || next.status === "unknown") return false;
  if (next.expiresAt != null && next.expiresAt < Math.floor(Date.now() / 1000)) return false;
  if (!previous) return true;
  if (next.updatedAt < previous.updatedAt) return false;
  // A generic completion only clears an earlier failure after a known restart.
  if (["failed", "interrupted", "closed"].includes(previous.status)) {
    if (next.updatedAt === previous.updatedAt) return false;
    if (next.status === "completed" && !(next.startedAt > previous.updatedAt)) return false;
  }
  return true;
}

export function nextAgentState(previous, value, updatedAt) {
  const next = { status: agentStatus(value), updatedAt };
  if (next.status === "completed") next.startedAt = previous?.status === "active" ? previous.updatedAt : previous?.startedAt;
  return supersedesAgentState(next, previous) ? next : null;
}

export function recordAgentStates(states, item, updatedAt, activeStaleSeconds) {
  if (!item) return;
  const child = item.agent_thread_id || item.agentThreadId;
  const entries = child ? [[child, { status: item.kind }]] : Object.entries(item.agents_states || item.agentsStates || {});
  for (const [id, value] of entries) {
    const next = nextAgentState(states[id], value?.status, updatedAt);
    if (next?.status === "active") next.expiresAt = updatedAt + activeStaleSeconds;
    if (next) states[id] = next;
  }
}

export function threadAgentStatus(thread, latestStatus = thread.turns?.at(-1)?.status) {
  if (thread.status?.type === "active") {
    return thread.status.activeFlags?.some(flag => ["waitingOnApproval", "waitingOnUserInput"].includes(flag)) ? "waiting" : "active";
  }
  if (thread.status?.type === "systemError") return "failed";
  if (thread.agentStatus) return agentStatus(thread.agentStatus);
  return latestStatus === "inProgress" ? "unknown" : agentStatus(latestStatus);
}

const providerOf = thread => thread.provider ?? "codex";

export function threadsWithHierarchy(threads) {
  const nodes = new Map();
  const pending = [...threads];
  while (pending.length) {
    const thread = pending.pop();
    if (isInternalThread(thread)) continue;
    const existing = nodes.get(thread.id);
    if (existing !== undefined) {
      // The mobile routes use a bare ID. Never pick a winner for an ambiguous ID.
      if (existing && providerOf(existing) !== providerOf(thread)) nodes.set(thread.id, null);
      continue;
    }
    const relationship = threadRelationship(thread);
    const { turns: _turns, subagents = [], _subagentStates, ...summary } = thread;
    const node = { ...summary, ...relationship, subagents: [], _subagentStates,
      ...(relationship.isSubagent ? { canAcceptDirectInput: false, agentStatus: threadAgentStatus(thread) } : {}) };
    nodes.set(thread.id, node);
    for (const child of subagents) {
      pending.push(child.provider || !thread.provider ? child : { ...child, provider: thread.provider });
    }
  }
  for (const node of nodes.values()) {
    if (!node?.isSubagent) continue;
    const parent = nodes.get(node.parentThreadId);
    if (parent && parent !== node && providerOf(node) === providerOf(parent)) parent.subagents.push(node);
  }
  // Missing parents and malformed cycles stay hidden; neither identifies a
  // user conversation. Forked conversations retain their independent roots.
  const roots = [];
  for (const { id } of threads) {
    const root = nodes.get(id);
    if (!root || root.isSubagent) continue;
    roots.push(root);
    nodes.delete(id); // Preserve the input order even when list pages overlap.
  }
  const visiting = [...roots];
  while (visiting.length) {
    const node = visiting.pop();
    node.subagents.sort((a, b) => (a.createdAt || 0) - (b.createdAt || 0) || a.id.localeCompare(b.id));
    for (const child of node.subagents) {
      const observed = node._subagentStates?.[child.id];
      if (observed && (child._statusFromHistory || !["active", "systemError"].includes(child.status?.type))
          && supersedesAgentState(observed, { status: child.agentStatus, updatedAt: child._agentStatusUpdatedAt || child.updatedAt || 0 })) {
        child.agentStatus = agentStatus(observed.status);
        // Rebuilding the project tree must not resurrect an earlier JSONL start.
        if (child._statusFromHistory && child.status?.type === "active"
            && ["completed", "failed", "interrupted", "closed"].includes(child.agentStatus)) {
          child.status = { type: "idle" };
        }
      }
      visiting.push(child);
    }
    delete node.isSubagent;
    delete node._subagentStates;
    delete node._agentStatusUpdatedAt;
    delete node._statusFromHistory;
  }
  return roots;
}

export function flattenThreads(threads) {
  const result = [];
  const pending = [...threads].reverse();
  const visited = new Set();
  while (pending.length) {
    const thread = pending.pop();
    if (visited.has(thread.id)) continue;
    visited.add(thread.id);
    result.push(thread);
    pending.push(...(thread.subagents || []).toReversed());
  }
  return result;
}

export function observedThreadIds(threads, subscribedIds) {
  const subscribed = new Set(subscribedIds);
  const observed = new Set(subscribed);
  for (const thread of flattenThreads(threads)) {
    if (subscribed.has(thread.id)) for (const child of flattenThreads(thread.subagents || [])) observed.add(child.id);
    if (thread.status?.type === "active" || ["active", "waiting", "pending"].includes(thread.agentStatus)) observed.add(thread.id);
  }
  return [...observed];
}
