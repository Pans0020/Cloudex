import crypto from "node:crypto";
import fs from "node:fs/promises";
import { isInternalThread, threadRelationship } from "./thread-hierarchy.js";

export function localThreadPermissions(thread, provider) {
  // A running main thread still needs its Stop control.
  const writable = (thread.provider == null || thread.provider === provider)
    && thread.canAcceptDirectInput !== false
    && !thread.readOnly && !thread.isSubagent && !threadRelationship(thread).isSubagent && !isInternalThread(thread);
  return { canAcceptDirectInput: writable,
    ...(writable && thread.status?.type !== "active" && thread.archived === true ? { archiveScope: "cloudex" } : {}) };
}

// Importing CLI history can refresh the in-memory transcript. Change only the
// archived flag on disk, serialized with the provider's existing state writes.
export async function restoreLocalArchive(backend, provider, threadId) {
  const state = await backend.load();
  function archivedRow(snapshot) {
    const rows = Array.isArray(snapshot?.threads) ? snapshot.threads.filter(thread => thread?.id === threadId) : [];
    if (rows.length !== 1 || !localThreadPermissions(rows[0], provider).archiveScope) {
      throw Object.assign(new Error("Archive changed. Refresh and try again."), { status: 409 });
    }
    return rows[0];
  }
  const write = backend.writePromise.then(async () => {
    const thread = archivedRow(state);
    const file = backend.stateFile;
    const raw = await fs.readFile(file, "utf8").catch(error => {
      if (error.code !== "ENOENT") throw error;
      return null;
    });
    const saved = raw && JSON.parse(raw);
    archivedRow(saved).archived = false;
    const tmp = `${file}.${crypto.randomUUID()}.tmp`;
    try {
      await fs.writeFile(tmp, JSON.stringify(saved, null, 2), { mode: 0o600 });
      await fs.rename(tmp, file);
      thread.archived = false;
    } finally {
      await fs.rm(tmp, { force: true }).catch(() => {});
    }
  }).catch(error => {
    if (error.status) throw error;
    throw Object.assign(new Error("Could not update local archive", { cause: error }), { status: 500 });
  });
  backend.writePromise = write.catch(() => {});
  return write;
}
