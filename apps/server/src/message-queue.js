import { hash } from "node:crypto";
import fs from "node:fs/promises";
import path from "node:path";

const fail = (message, status = 409) => Object.assign(new Error(message), { status });
const terminal = new Set(["completed", "failed", "interrupted", "cancelled", "canceled"]);
const directoryChanged = "目录已变化，请先核对原队列后继续或移除旧消息";
// A receipt from the previous directory must never be part of a logged or serialized error.
const lateReceipts = new WeakMap();
const stripScope = body => {
  delete body?.scope;
  delete body?.directoryScope;
};

// One journal per controller. Per-thread workers never dispatch two turns concurrently.
export class MessageQueue {
  static retainReceipt(error, turnId) {
    if (typeof turnId === "string" && turnId.trim() && turnId.length <= 200) lateReceipts.set(error, turnId);
  }
  constructor({ file, send, inspect, changed = () => {}, scope = () => undefined, checkDestination = () => {} }) {
    this.file = file; this.send = send; this.inspect = inspect; this.changed = changed;
    this.scope = scope;
    this.checkDestination = checkDestination;
    this.state = { threads: {} }; this.serial = Promise.resolve(); this.workers = new Map();
    this.loaded = null;
  }
  load() {
    return this.loaded ||= (async () => {
      try {
        const state = JSON.parse(await fs.readFile(this.file, "utf8"));
        if (!state?.threads || typeof state.threads !== "object") throw new Error("Invalid queue journal");
        this.state = state;
        for (const thread of Object.values(this.state.threads)) {
          for (const item of thread.items) {
            stripScope(item.body);
            if (item.status !== "dispatching") continue;
            item.status = "unconfirmed"; item.error = "服务器在发送期间重启，请先核对会话"; thread.paused = true;
          }
        }
      } catch (error) { if (error.code !== "ENOENT") throw error; }
    })();
  }
  requiresReview(threadId) {
    return Object.hasOwn(this.state.threads, threadId) && this.state.threads[threadId].scope !== this.scope();
  }
  copyThread(threadId, scope) {
    if (!Object.hasOwn(this.state.threads, threadId)) return { paused: false, items: [], revision: 0, scope };
    const thread = structuredClone(this.state.threads[threadId]);
    if (thread.scope !== scope) {
      for (const item of thread.items) if (["dispatching", "running"].includes(item.status)) {
        item.status = "unconfirmed"; item.error = directoryChanged;
      }
    }
    return thread;
  }
  async mutate(threadId, change) {
    if (typeof threadId !== "string" || !/^[a-zA-Z0-9_.:-]{1,200}$/.test(threadId) || threadId in Object.prototype || threadId === "prototype") throw fail("Invalid thread ID", 422);
    await this.load();
    const operation = this.serial.then(async () => {
      const scope = this.scope();
      const thread = this.copyThread(threadId, scope);
      if (change(thread) === false) return;
      thread.revision = (thread.revision || 0) + 1;
      const next = { ...this.state, threads: { ...this.state.threads, [threadId]: thread } };
      await fs.mkdir(path.dirname(this.file), { recursive: true, mode: 0o700 });
      const temporary = `${this.file}.tmp`;
      await fs.writeFile(temporary, JSON.stringify(next), { mode: 0o600 });
      await fs.rename(temporary, this.file);
      this.state = next;
      const snapshot = this.snapshot(threadId);
      if (scope === this.scope() && thread.scope === scope) this.changed(threadId, snapshot);
      return snapshot;
    });
    this.serial = operation.catch(() => {});
    return operation;
  }
  snapshot(threadId) {
    const scope = this.scope();
    const thread = this.copyThread(threadId, scope);
    // Project the safety pause without overwriting a deliberate user pause.
    if (thread.scope !== scope) thread.paused = true;
    for (const item of thread.items) if (item.privateTurnId) {
      item.turnId = null;
      delete item.privateTurnId;
    }
    delete thread.scope;
    return thread;
  }
  async list(threadId) { await this.load(); await this.serial; return this.snapshot(threadId); }
  async write(threadId, scope, change) {
    if (scope !== this.scope()) throw fail(directoryChanged);
    const snapshot = await this.mutate(threadId, thread => {
      if (scope !== this.scope()) throw fail(directoryChanged);
      // Ownership may have changed while another queue write held the journal.
      this.checkDestination(threadId);
      change(thread);
    });
    if (scope !== this.scope()) throw fail(directoryChanged);
    this.checkDestination(threadId);
    this.kick(threadId);
    return snapshot;
  }
  async add(threadId, data, scope = this.scope()) {
    return this.write(threadId, scope, thread => {
      if (typeof data.id !== "string" || !/^[a-zA-Z0-9-]{8,80}$/.test(data.id)) throw fail("A stable message ID is required", 422);
      if (typeof data.message !== "string" || !data.message.trim() || data.message.length > 100000) throw fail("Invalid queued message", 422);
      if (thread.items.some(item => item.id === data.id)) return; // Retry acknowledges the original snapshot.
      const unfinished = thread.items.filter(item => !["completed", "cancelled"].includes(item.status)).length;
      if (thread.scope !== scope && unfinished) throw fail(directoryChanged);
      if (unfinished >= 100) throw fail("Queue limit is 100 messages", 422);
      thread.scope = scope;
      const body = structuredClone(data);
      stripScope(body);
      thread.items.push({ id: data.id, body, status: "pending", createdAt: Date.now(), turnId: null, error: null });
    });
  }
  pauseForArchive(threadId) {
    const scope = this.scope();
    return this.mutate(threadId, thread => {
      if (thread.scope !== scope || scope !== this.scope() || thread.paused || !thread.items.length) return false;
      thread.paused = true;
    });
  }
  async update(threadId, data, scope = this.scope()) {
    return this.write(threadId, scope, thread => {
      if (data.action === "pause") { thread.paused = true; return; }
      if (data.action === "resume") {
        if (thread.items.some(item => item.status === "unconfirmed")) throw fail("先核对待确认消息；不能自动重发");
        thread.scope = scope;
        thread.paused = false;
        for (const item of thread.items) if (item.status === "blocked") { item.status = "pending"; item.error = null; }
        return;
      }
      const index = thread.items.findIndex(item => item.id === data.id);
      const item = thread.items[index];
      if (!item && data.action === "cancel" && /^[a-zA-Z0-9-]{8,80}$/.test(data.id || "")) {
        thread.items.push({ id: data.id, body: { message: String(data.message || "") }, status: "cancelled", createdAt: Date.now(), turnId: null });
        return;
      }
      if (!item) throw fail("Queued message not found", 404);
      if (data.action === "cancel" && item.status === "cancelled") return;
      if (["running", "dispatching", "completed", "cancelled"].includes(item.status)) throw fail("This message is no longer editable");
      if (data.action === "cancel") { item.status = "cancelled"; return; }
      if (item.status === "failed") throw fail("失败消息只能移除；需要重试时请新建消息");
      if (item.status === "unconfirmed") throw fail("发送结果待确认，请先核对会话；取消只会停止追踪，不撤销已发送消息");
      if (data.action === "edit") {
        if (typeof data.message !== "string" || !data.message.trim() || data.message.length > 100000) throw fail("Invalid message", 422);
        // Check just this message inside the serialized write. Moving other
        // items must not invalidate an editor, and lost replies can be retried.
        if (Object.hasOwn(data, "expectedMessageSHA256")) {
          const expected = data.expectedMessageSHA256;
          if (typeof expected !== "string" || !/^[0-9a-f]{64}$/.test(expected)) throw fail("Invalid message digest", 422);
          if (data.message !== item.body.message && hash("sha256", item.body.message) !== expected) {
            throw fail("排队消息已更新，请核对最新内容", 412);
          }
        }
        item.body.message = data.message;
      } else if (data.action === "up") {
        const previous = thread.items.findLastIndex((value, i) => i < index && ["pending", "blocked"].includes(value.status));
        if (previous >= 0) [thread.items[index], thread.items[previous]] = [thread.items[previous], thread.items[index]];
      } else throw fail("Unsupported queue action", 422);
    });
  }
  kick(threadId) {
    if (this.workers.has(threadId)) return this.workers.get(threadId);
    const worker = this.step(threadId).catch(error => console.warn("Queue:", error.message)).finally(() => this.workers.delete(threadId));
    this.workers.set(threadId, worker); return worker;
  }
  async tick() {
    await this.load();
    const scope = this.scope();
    const active = Object.entries(this.state.threads).filter(([, thread]) => thread.scope === scope &&
      thread.items.some(item => item.status === "running" || (!thread.paused && item.status === "pending")));
    await Promise.all(active.map(([id]) => this.kick(id)));
  }
  async step(threadId) {
    const scope = this.scope();
    const thread = await this.list(threadId);
    if (scope !== this.scope() || this.requiresReview(threadId)) return;
    if (!thread.items.some(item => ["pending", "running"].includes(item.status))) return;
    const running = thread.items.find(item => item.status === "running");
    if (!running && (thread.paused || thread.items.some(item => ["dispatching", "unconfirmed", "blocked"].includes(item.status)))) return;
    const detail = await this.inspect(threadId, running?.turnId);
    if (scope !== this.scope()) return;
    if (running) {
      const turn = detail.turns?.find(turn => turn.id === running.turnId);
      if (turn && terminal.has(turn.status)) await this.finish(threadId, turn.id, turn.status);
      return;
    }
    if (detail.busy || detail.thread?.status?.type === "active" || detail.turns?.at(-1)?.status === "inProgress") return;
    let claimed;
    await this.mutate(threadId, current => {
      if (scope !== this.scope() || current.scope !== scope || current.paused) return false;
      if (current.items.some(item => ["running", "dispatching", "unconfirmed", "blocked"].includes(item.status))) return false;
      const item = current.items.find(item => item.status === "pending");
      if (!item) return false;
      item.status = "dispatching"; claimed = structuredClone(item);
    });
    if (!claimed || scope !== this.scope()) return;
    try {
      const result = await this.send(threadId, { ...claimed.body, clientUserMessageId: claimed.id }, scope);
      const turn = result.turn;
      if (!turn?.id) throw new Error("发送结果缺少轮次 ID，请核对会话");
      await this.mutate(threadId, current => {
        const item = current.items.find(item => item.id === claimed.id);
        if (current.scope !== scope || !["dispatching", "unconfirmed"].includes(item?.status)) return false;
        item.turnId = turn.id;
        if (item.status === "dispatching") item.status = "running";
        else item.privateTurnId = true;
      });
      if (scope === this.scope() && terminal.has(turn.status)) await this.finish(threadId, turn.id, turn.status);
    } catch (error) {
      await this.mutate(threadId, current => {
        const item = current.items.find(item => item.id === claimed.id);
        if (current.scope !== scope) return false;
        if (["dispatching", "unconfirmed"].includes(item?.status) && lateReceipts.has(error)) {
          item.turnId = lateReceipts.get(error);
          item.privateTurnId = true;
          if (item.status === "unconfirmed") return;
        }
        if (item?.status !== "dispatching") return false;
        // Transport errors can happen after Codex accepted the turn. Never retry them automatically.
        const rejected = error.sendUnconfirmed === false || error.error?.code != null
          || (error.status >= 400 && error.status < 500) || /active writer/i.test(error.message);
        item.status = error.sendUnconfirmed === true || !rejected ? "unconfirmed" : "blocked";
        item.error = error.message; current.paused = true;
      });
    }
  }
  async finish(threadId, turnId, status) {
    const scope = this.scope();
    await this.load();
    if (scope !== this.scope() || this.requiresReview(threadId) || !turnId || !terminal.has(status)) return;
    if (!this.state.threads[threadId]?.items?.some(item => item.turnId === turnId && item.status === "running")) return;
    await this.mutate(threadId, thread => {
      if (scope !== this.scope() || thread.scope !== scope) return false;
      const item = thread.items.find(item => item.turnId === turnId && item.status === "running");
      if (!item) return false;
      item.status = status === "completed" ? "completed" : "failed";
      if (status !== "completed") { item.error = `任务${status}，后续队列已暂停`; thread.paused = true; }
    });
  }
}
