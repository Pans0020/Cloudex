// Run with "node docs/bugfix/probes/history-sync.mjs". Loopback, temporary histories, no model calls.
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { once } from "node:events";
import fs from "node:fs/promises";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { setTimeout as delay } from "node:timers/promises";

const root = await fs.mkdtemp(path.join(os.tmpdir(), "cloudex-sync-"));
const sessions = path.join(root, "sessions");
await fs.mkdir(sessions);
Object.assign(process.env, {
  HOST: "127.0.0.1", CODEX_HOME: root, CODEX_SESSIONS_DIR: sessions, CLOUDEX_STATE_DIR: root,
  CODEX_BIN: path.join(root, "unused-cli"), CODEX_CONTROL_SOCKET: path.join(root, "unused.sock"),
  AUTH_TOKEN: randomUUID(), CLOUDEX_AGENT_PROVIDER: "codex", CLOUDEX_HISTORY_SOURCE: "cli-local",
});
const { handle, notifyHistoryChanged, errorResponse } = await import("../../../apps/server/src/server.js");
const { watchCliSessions } = await import("../../../apps/server/src/cli-sessions.js");
const parent = randomUUID(), child = randomUUID();
const rollout = id => path.join(sessions, "rollout-2026-12-31-" + id + ".jsonl");
const row = (type, payload) => JSON.stringify({ type, payload, timestamp: new Date().toISOString() }) + "\n";
const event = (type, turn_id, fields) => row("event_msg", { type, turn_id, ...fields });
const server = http.createServer((req, res) =>
  handle(req, res, new URL(req.url, "http://localhost")).catch(error => errorResponse(res, error)));
const abort = new AbortController();
const request = async route => {
  const reply = await fetch("http://127.0.0.1:" + server.address().port + "/api/" + route, {
    headers: { Authorization: "Bearer " + process.env.AUTH_TOKEN }, signal: abort.signal,
  });
  assert.equal(reply.status, 200);
  return reply;
};

async function* events() {
  let buffer = "";
  const response = await request("events?view=mobile");
  for await (const chunk of response.body.pipeThrough(new TextDecoderStream())) {
    buffer += chunk;
    while (buffer.includes("\n\n")) {
      const i = buffer.indexOf("\n\n");
      const message = buffer.slice(0, i);
      buffer = buffer.slice(i + 2);
      if (!message.includes("event: threads/changed")) continue;
      const payload = JSON.parse(message.match(/^data: (.*)$/m)[1]);
      const threads = payload.projects.flatMap(project => project.threads);
      assert.deepEqual(threads.map(t => t.id), [parent]);
      assert.equal(threads[0].subagents[0].id, child);
      yield threads[0].subagents[0].agentStatus;
    }
  }
}

const samples = [], idle = [], snapshots = events();
function stats(values) {
  const sorted = values.toSorted((a, b) => a - b);
  const quantile = q => Number(sorted[Math.ceil(q * sorted.length) - 1].toFixed(1));
  return { transitions: sorted.length, medianMs: quantile(0.5), p95Ms: quantile(0.95), maxMs: quantile(1) };
}
async function waitForStatus(status) {
  const timer = setTimeout(() => abort.abort(new Error("Never saw child status " + status)), 5000);
  try {
    for (;;) {
      const next = await snapshots.next();
      assert.equal(next.done, false);
      if (next.value === status) return;
    }
  } finally { clearTimeout(timer); }
}
let stop;
try {
  for (const id of [parent, child]) {
    await fs.writeFile(rollout(id), row("session_meta", { id, cwd: "/cloudex-fixture", parent_thread_id: id === child ? parent : null })
      + event("task_started", "base") + event("user_message", "base", { message: "sample" }) + event("task_complete", "base"));
  }
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  stop = watchCliSessions(notifyHistoryChanged, { getObservedThreadIds: () => [parent, child] });
  await waitForStatus("completed");
  for (let i = 1; i <= 13; i++) {
    const id = "turn-" + i;
    for (const active of [true, false]) {
      // Let the watcher settle before measuring the first change after a pause.
      if (i > 10) await delay(350);
      const input = active ? event("task_started", id) + event("user_message", id, { message: id })
        : event("agent_message", id, { message: "done" }) + event("task_complete", id);
      const start = performance.now();
      await fs.appendFile(rollout(child), input);
      await waitForStatus(active ? "active" : "completed");
      (i > 10 ? idle : samples).push(performance.now() - start);
    }
  }
  const detail = await (await request("threads/" + child + "?view=compact")).json();
  assert.equal(detail.thread.canAcceptDirectInput, false);
  assert.equal(detail.turns.at(-1).id, "turn-13");
  console.log({ consecutive: stats(samples), afterPause: stats(idle) });
} finally {
  stop?.();
  try { await snapshots.return(); }
  finally {
    abort.abort();
    server.close();
    server.closeAllConnections();
    await fs.rm(root, { recursive: true, force: true });
  }
}
