import http from "node:http";
import { gzip } from "node:zlib";
import crypto from "node:crypto";
import os from "node:os";
import fs from "node:fs/promises";
import syncFs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";
import { execFile as execFileCallback } from "node:child_process";
import { promisify } from "node:util";
import { config, validateProviderCommands } from "./config.js";
import { CodexClient, CodexError } from "./codex-client.js";
import { approvalFromRequest } from "./codex-approvals.js";
import { clearIndexedHistory, turnWindow } from "./codex-history-index.js";
import { codexPages, loadNativeItems, readNativeThread } from "./codex-pages.js";
import { imageArtifact, isHiddenAgentMessage, nativeItem } from "./codex-items.js";
import { clearMobileHistory, mobileHistoryPage } from "./mobile-history.js";
import { archiveCliThread, clearForkHistory, cliForkSources, cliMessageReader, findSessionFiles, listCliThreads, readCliThreadById, supportsCompressedHistory, threadIdFromPath, watchCliSessions } from "./cli-sessions.js";
import {
  isWindowsPlatform,
  resumeThread as resumeWindowsThread,
  startNewThread as startWindowsThread,
  stopThread as stopWindowsThread,
} from "./windows-cli.js";
import { printConnectionQRCode } from "./connection-qr.js";
import { isPathInside, normalizeAllowedPath } from "./file-roots.js";
import { listModelsViaStdio } from "./app-server-stdio.js";
import { QwenProvider } from "./qwen-provider.js";
import { ClaudeProvider } from "./claude-provider.js";
import { restoreLocalArchive } from "./cli-thread-archive.js";
import { collaborationModeParams } from "./collaboration-mode.js";
import { MessageQueue } from "./message-queue.js";
import { createInlineMediaCache } from "./inline-media.js";
import { flattenThreads, isInternalThread, nextAgentState, observedThreadIds, supersedesAgentState, threadAgentStatus, threadRelationship, threadsWithHierarchy } from "./thread-hierarchy.js";

const client = new CodexClient();
const qwenProvider = new QwenProvider();
const claudeProvider = new ClaudeProvider();
const execFile = promisify(execFileCallback);
const subscribers = new Map();
const unsubscribeTimers = new Map();
const ownedRunningThreads = new Map();
const archivingThreads = new Set();
const pendingWrites = new Set();
const recentWrites = new Set();
const globalSubscribers = new Set();
const eventHistory = new Map();
// Keep only identifiers for live removals. Unlike the replay buffer, these
// must survive token churn, switching threads and a temporary disconnect.
const removedItems = new Map();
let historyAccount = 0;
const forkSources = new Map();
// Remote forks can inherit from a conversation that no phone has opened.
// The scoped directory needs just one parent ID per fork, never its transcript.
const remoteForkParents = new Map();
const pendingApprovals = new Map();
const pendingInputs = new Map();
const EVENT_HISTORY_LIMIT = 250;
const EVENT_HISTORY_BYTES = 2 * 1024 * 1024;
const APPROVAL_HISTORY_FILE = path.join(config.stateDir, "approval-history.json");
const UPLOAD_ROOT = path.join(config.stateDir, "uploads");
const INLINE_MEDIA_ROOT = path.join(config.stateDir, "inline-media");
const inlineMedia = createInlineMediaCache(INLINE_MEDIA_ROOT);
const eventEpoch = crypto.randomUUID();
const MAX_IMAGE_BYTES = 10 * 1024 * 1024;
const messageQueue = new MessageQueue({
  file: path.join(config.stateDir, "message-queue.json"),
  scope: directoryScope,
  checkDestination: assertUniqueProvider,
  send: (threadId, data, scope) => sendThreadMessage(threadId, data, scope, true),
  inspect: async (threadId, turnId) => ({
    ...await readThreadDetail(threadId, { messagesOnly: true, limit: 1, around: turnId }),
    busy: ownedRunningThreads.has(threadId),
  }),
  changed: (threadId, queue) => broadcastGlobal("queue/changed", { threadId, ...queue }),
});
let approvalHistory = null;
let approvalHistoryLoadPromise = null;
let approvalHistoryWrite = Promise.resolve();
let eventSequence = 0;
let latestThreadSignature = "";
let latestProjectSnapshot = null;
let syncInFlight = false;
let syncAgainReason = null;
let syncTimer = null;
let syncDueAt = 0;
let nextListScan = 0;
let syncInterval = null;
let stopWatchingSessions = null;
let archiveRevision = 0;
let accountRevision = 0;
// The remote directory belongs to a single upstream session. An opaque
// generation also lets a returning phone detect a missed account event.
let remoteDirectoryScope = crypto.randomUUID();
function directoryScope() {
  return config.historySource !== "cli-local" && hasCodexProvider() ? remoteDirectoryScope : undefined;
}
// Keep the original request scope through every await, including the
// app-server handshake. A dispatched write must never be retried blindly.
function checkDirectoryScope(scope, sendUnconfirmed = false) {
  if (scope !== directoryScope()) {
    throw Object.assign(new Error("主机目录已变化，请刷新并核对发送结果"), { status: 409, sendUnconfirmed });
  }
}

async function scopedWrite(method, params, scope) {
  const check = () => {
    checkDirectoryScope(scope);
    assertUniqueProvider(params.threadId);
  };
  check();
  const reply = await client.request(method, params, check);
  try { checkDirectoryScope(scope, true); }
  catch (error) {
    if (method === "turn/start") MessageQueue.retainReceipt(error, (reply?.turn ?? reply)?.id);
    throw error;
  }
  return reply;
}

const unsupportedThreadMethods = new Set();
const metadataThreadId = /^[a-zA-Z0-9_.:-]{1,200}$/;
let historyChangeTimer = null;
let nextHistoryNotice = 0;
const changeBatchMs = 16;
const minRefreshIntervalMs = 80;
const changedHistoryThreads = new Set();
let latestThreadHierarchy = [];
let latestThreadIndex;
let pendingReadStates;

function setDirectory(threads) {
  latestThreadHierarchy = threads;
  latestThreadIndex = undefined;
}

function listedThread(id) {
  // A search can read hundreds of conversations from a single snapshot.
  latestThreadIndex ??= new Map(flattenThreads(latestThreadHierarchy).map(thread => [thread.id, thread]));
  return latestThreadIndex.get(id);
}
const apiAgentStatusCache = new Map();
const runtimeSubagentStates = new Map();

async function loadApprovalHistory() {
  if (approvalHistory) return approvalHistory;
  if (!approvalHistoryLoadPromise) {
    approvalHistoryLoadPromise = (async () => {
      try {
        const value = JSON.parse(await fs.readFile(APPROVAL_HISTORY_FILE, "utf8"));
        approvalHistory = Array.isArray(value) ? value : [];
      } catch {
        approvalHistory = [];
      }
      return approvalHistory;
    })();
  }
  return approvalHistoryLoadPromise;
}

function approvalResolutionText(approval, decision) {
  const title = ({ decline: "用户已禁止操作", cancel: "用户已取消任务",
    acceptForSession: "用户已允许本会话中的同类操作", accept: "用户已允许操作" })[decision] || "审批已处理";
  const details = [];
  if (approval.reason) details.push(`说明：${approval.reason}`);
  const context = approval.networkApprovalContext;
  if (context?.host) {
    const scheme = context.protocol ? `${context.protocol}://` : "";
    const port = context.port ? `:${context.port}` : "";
    details.push(`网络：${scheme}${context.host}${port}`);
  }
  if (approval.permissionSummary) details.push(`权限：${approval.permissionSummary}`);
  if (approval.command) details.push(`命令：${approval.redactedCommand ?? approval.command}`);
  const targetPath = approval.grantRoot || approval.cwd;
  if (targetPath) details.push(`路径：${targetPath}`);
  return details.length > 0 ? `${title}\n${details.join("\n")}` : title;
}

async function recordApprovalResolution(approval, decision) {
  if (!approval?.threadId || !approval?.turnId || typeof decision !== "string") return;
  const history = await loadApprovalHistory();
  const id = approval.receiptId;
  const record = {
    id,
    threadId: approval.threadId,
    turnId: approval.turnId,
    item: {
      type: "commandExecution",
      id,
      command: approvalResolutionText(approval, decision),
      activity: "approval",
      status: ["decline", "cancel"].includes(decision) ? "declined" : "completed",
      exitCode: null,
      duration: null,
      createdAt: Date.now() / 1000,
    },
  };
  const existingIndex = history.findIndex((value) => value.id === id);
  if (existingIndex >= 0) history[existingIndex] = record;
  else history.push(record);
  if (history.length > 2000) history.splice(0, history.length - 2000);
  approvalHistoryWrite = approvalHistoryWrite.catch(() => {}).then(async () => {
    await fs.mkdir(path.dirname(APPROVAL_HISTORY_FILE), { recursive: true, mode: 0o700 });
    const temporary = APPROVAL_HISTORY_FILE + "." + crypto.randomUUID();
    try {
      await fs.writeFile(temporary, JSON.stringify(history), { mode: 0o600, flag: "wx" });
      await fs.rename(temporary, APPROVAL_HISTORY_FILE);
    } finally {
      await fs.rm(temporary, { force: true });
    }
  });
  await approvalHistoryWrite;
}

async function mergeApprovalHistory(threadId, turns) {
  const history = await loadApprovalHistory();
  const byTurn = new Map();
  for (const record of history) {
    if (record.threadId !== threadId || !record.turnId || !record.item) continue;
    if (!byTurn.has(record.turnId)) byTurn.set(record.turnId, []);
    byTurn.get(record.turnId).push(record.item);
  }
  return turns.map((turn) => {
    const approvalItems = byTurn.get(turn.id) || [];
    if (approvalItems.length === 0) return turn;
    const items = [...(turn.items || [])];
    const existingIDs = new Set(items.map((item) => item.id).filter(Boolean));
    items.push(...approvalItems.filter((item) => !existingIDs.has(item.id)));
    const orderedItems = items.map((item, index) => ({ item, index })).sort((left, right) => {
      const leftTime = left.item.createdAt ?? Number.MAX_SAFE_INTEGER;
      const rightTime = right.item.createdAt ?? Number.MAX_SAFE_INTEGER;
      return leftTime === rightTime ? left.index - right.index : leftTime - rightTime;
    }).map(({ item }) => item);
    return { ...turn, items: orderedItems };
  });
}

function configuredCodexReasoningEffort() {
  try {
    const raw = syncFs.readFileSync(config.codexConfigPath, "utf8");
    return raw.match(/^\s*model_reasoning_effort\s*=\s*["']([^"']+)["']/m)?.[1] || null;
  } catch {
    return null;
  }
}

function normalizeModel(model, configuredDefault = null) {
  const id = model?.id || model?.model || model?.slug;
  if (!id) return null;
  const rawLevels = model.supportedReasoningEfforts
    || model.supportedReasoningLevels
    || model.supported_reasoning_levels
    || [];
  const supportedReasoningEfforts = rawLevels
    .map((level) => {
      if (typeof level === "string") return { reasoningEffort: level, description: null };
      const reasoningEffort = level?.reasoningEffort || level?.effort || level?.reasoning_level || level?.level;
      return reasoningEffort
        ? { reasoningEffort, description: level.description || null }
        : null;
    })
    .filter(Boolean);
  const supportedReasoningLevels = supportedReasoningEfforts.map(({ reasoningEffort, description }) => ({
    effort: reasoningEffort,
    description,
  }));
  const configuredSupportedDefault = configuredDefault
    && supportedReasoningEfforts.some(({ reasoningEffort }) => reasoningEffort === configuredDefault)
    ? configuredDefault
    : null;
  const defaultReasoningEffort = configuredSupportedDefault
    || model.defaultReasoningEffort
    || model.defaultReasoningLevel
    || model.default_reasoning_level
    || supportedReasoningEfforts[0]?.reasoningEffort
    || null;
  return {
    ...model,
    id,
    model: model.model || id,
    displayName: model.displayName || model.display_name || id,
    defaultReasoningLevel: defaultReasoningEffort,
    supportedReasoningLevels,
    defaultReasoningEffort,
    supportedReasoningEfforts,
    hidden: model.hidden ?? model.visibility === "hide",
  };
}

function usesWindowsCliFallback() {
  return isWindowsPlatform() && config.historySource === "cli-local" && (!client.socket || client.socket.closed);
}

const cliProviders = { qwen: qwenProvider, claude: claudeProvider };
const threadProviders = new Map();
let providerConflictRevision = 0;

function hasCodexProvider() {
  return config.providers.includes("codex");
}

function supportsThreadMethod(method) {
  return hasCodexProvider() && !usesWindowsCliFallback() && !unsupportedThreadMethods.has(method);
}

async function requestThreadMethod(method, params, revision) {
  const check = () => {
    if (accountRevision !== revision) throw Object.assign(new Error("Account changed"), { status: 409 });
    assertUniqueProvider(params.threadId);
  };
  check();
  try {
    const result = await client.request(method, params, check);
    assertUniqueProvider(params.threadId, method !== "thread/goal/get");
    return result;
  } catch (error) {
    if (error.error?.code === -32601 && revision === accountRevision) {
      unsupportedThreadMethods.add(method);
      error.status = 501;
    }
    throw error;
  }
}

function rememberProvider(threadId, provider) {
  if (config.providers.length === 1) return;
  const previous = threadProviders.get(threadId);
  if (previous === undefined) threadProviders.set(threadId, provider);
  else if (previous !== null && previous !== provider) {
    threadProviders.set(threadId, null);
    providerConflictRevision++;
    eventHistory.delete(threadId);
    for (const stream of subscribers.get(threadId) || []) stream.cloudexExpire();
    // Withdraw the phone UI without answering or discarding the upstream request.
    for (const [kind, pending] of [["input", pendingInputs], ["approval", pendingApprovals]]) {
      for (const [id, entry] of pending) {
        const request = entry[kind];
        if (request.threadId === threadId) broadcastGlobal(kind + "/resolved", { id, requestKey: request.requestKey });
      }
    }
    latestProjectSnapshot = null;
    scheduleThreadSync("provider-conflict");
  }
}

function hasProviderConflict(threadId) {
  return threadProviders.get(threadId) === null;
}

function assertUniqueProvider(threadId, dispatched = false) {
  if (hasProviderConflict(threadId)) {
    throw Object.assign(new Error("Thread ID belongs to multiple providers"), { status: 409,
      ...(dispatched ? { sendUnconfirmed: true } : {}) });
  }
}

function visibleRequests(pending, kind) {
  return [...pending.values()].map(entry => entry[kind]).filter(request => !hasProviderConflict(request.threadId));
}

async function providerForThread(threadId, verifyLocal = false) {
  if (config.providers.length === 1) return config.providers[0];
  // A fresh import can invalidate even a previously unambiguous routing entry.
  const discovery = pendingThreadLists.get(false);
  if (discovery) await discovery.read;
  if (!threadProviders.has(threadId) || (verifyLocal && cliProviders[threadProviders.get(threadId)])) {
    const providers = config.providers.filter(name => name !== "codex");
    const found = await Promise.all(providers.map(name => cliProviders[name].hasThread(threadId)));
    const matches = providers.filter((_, index) => found[index]);
    // Imported CLI sessions can share a bare UUID with each other or Codex.
    if (matches.length === 1 && hasCodexProvider() && await codexHasThread(threadId)) matches.push("codex");
    for (const name of matches) rememberProvider(threadId, name);
  }
  assertUniqueProvider(threadId);
  const known = threadProviders.get(threadId);
  if (known) return known;
  if (hasCodexProvider()) return "codex";
  throw Object.assign(new Error("Thread not found"), { status: 404 });
}

async function archiveProvider(threadId, expected) {
  const provider = await providerForThread(threadId, true);
  if (!config.providers.includes(provider) || (expected !== undefined && expected !== provider)) {
    throw Object.assign(new Error("Archive provider changed"), { status: 409 });
  }
  return provider;
}

async function codexHasThread(threadId) {
  if (config.historySource === "cli-local") {
    return (await findSessionFiles()).some(file => threadIdFromPath(file) === threadId);
  }
  try {
    const result = await client.request("thread/read", { threadId, includeTurns: false });
    if ((result.thread || result).id !== threadId) {
      throw Object.assign(new Error("Could not verify thread ownership"), { status: 409 });
    }
    return true;
  } catch (error) {
    if (error.status === 404 || error.error && /thread .*not found|no rollout found/i.test(error.message)) return false;
    throw error;
  }
}

async function providerRows(load) {
  const results = await Promise.allSettled(config.providers.map(load));
  if (results.every(result => result.status === "rejected")) throw results[0].reason;
  return results.flatMap((result, index) => result.status === "fulfilled"
    ? result.value.map(row => ({ ...row, provider: config.providers[index] })) : []);
}

function normalizeModelsResponse(result, configuredDefault = null) {
  const data = Array.isArray(result?.data)
    ? result.data
    : (Array.isArray(result?.models) ? result.models : []);
  return {
    ...result,
    data: data.map((model) => normalizeModel(model, configuredDefault)).filter(Boolean),
  };
}

async function listModels() {
  const load = async name => {
    if (name !== "codex") return cliProviders[name].listModels();
    const models = usesWindowsCliFallback() ? await listModelsViaStdio({ codexBin: config.codexBin }) : await client.listModels();
    return normalizeModelsResponse(models, configuredCodexReasoningEffort());
  };
  if (config.providers.length === 1) return load(config.providers[0]);
  return { data: await providerRows(async name => (await load(name)).data || []) };
}

function json(res, status, body, { accountBound = false } = {}) {
  const payload = JSON.stringify(body);
  const headers = {
    "content-type": "application/json; charset=utf-8",
    "cache-control": "no-store",
    "access-control-allow-origin": "*",
    vary: "Accept-Encoding",
  };
  const encodings = res.req?.headers?.["accept-encoding"] || "";
  if (payload.length >= 2048 && res.req?.method === "GET"
      && encodings.split(",").some(value => /^\s*gzip\s*(?:;\s*q=(?:1(?:\.0+)?|0?\.\d*[1-9]\d*))?\s*$/i.test(value))) {
    // Compression yields to the event loop after the route's last check.
    // Mixed directories can lose a previously unique owner even on the same account.
    const revision = accountBound || directoryScope() ? accountRevision : null;
    const owners = providerConflictRevision;
    return gzip(payload, { level: 1 }, (error, compressed) => {
      if (res.destroyed) return;
      if (owners !== providerConflictRevision || (revision !== null && revision !== accountRevision)) {
        return json(res, 409, { error: "Directory changed" });
      }
      if (!error) headers["content-encoding"] = "gzip";
      res.writeHead(status, headers);
      res.end(error ? payload : compressed);
    });
  }
  res.writeHead(status, headers);
  res.end(payload);
}

function fileContentType(filePath) {
  const extension = path.extname(filePath).toLowerCase();
  return ({
    ".txt": "text/plain; charset=utf-8",
    ".md": "text/markdown; charset=utf-8",
    ".json": "application/json; charset=utf-8",
    ".js": "text/javascript; charset=utf-8",
    ".ts": "text/plain; charset=utf-8",
    ".swift": "text/plain; charset=utf-8",
    ".html": "text/html; charset=utf-8",
    ".css": "text/css; charset=utf-8",
    ".xml": "application/xml; charset=utf-8",
    ".pdf": "application/pdf",
    ".png": "image/png",
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".gif": "image/gif",
    ".webp": "image/webp",
    ".svg": "image/svg+xml",
  })[extension] || "application/octet-stream";
}

const MAX_FILE_PREVIEW_BYTES = 50 * 1024 * 1024;

async function sendFilePreview(res, candidate, previewRoot = null) {
  const { target: filePath } = await normalizeWorkspacePath(candidate);
  if (previewRoot) {
    const { target: root } = await normalizeWorkspacePath(previewRoot);
    if (!isPathInside(root, filePath)) {
      const error = new Error("HTML resources must remain inside the document directory");
      error.status = 403;
      throw error;
    }
  }
  const metadata = await fs.stat(filePath);
  if (!metadata.isFile()) {
    const error = new Error("Path is not a file");
    error.status = 422;
    throw error;
  }
  if (metadata.size > MAX_FILE_PREVIEW_BYTES) {
    const error = new Error("File is too large to preview (maximum 50 MB)");
    error.status = 413;
    throw error;
  }
  const data = await fs.readFile(filePath);
  res.writeHead(200, {
    "content-type": fileContentType(filePath),
    "content-length": data.length,
    "cache-control": "no-store",
    "access-control-allow-origin": "*",
  });
  res.end(data);
}

export function errorResponse(res, error) {
  const writerBusy = /already has an active writer/i.test(error.message || "");
  const status = writerBusy ? 409 : error.status || (error instanceof CodexError ? 502 : 400);
  json(res, status, { error: writerBusy
    ? "此会话正由其他客户端占用写入权。仅切换电脑端对话不会释放；请关闭占用该会话的客户端后重试。"
    : error.message || "Request failed",
    ...(error.sendUnconfirmed === undefined ? {} : { sendUnconfirmed: error.sendUnconfirmed }),
    ...(error.queuePaused === true ? { queuePaused: true } : {}),
  });
}

function writeResultUnconfirmed(error) {
  // A JSON-RPC rejection is a confirmed failure; a lost transport reply may
  // have followed an accepted write and must never cause an automatic retry.
  return error.sendUnconfirmed ?? (!error.error && !(error.status >= 400 && error.status < 500));
}

function checkWriteKey(threadId, clientId) {
  const key = clientId && JSON.stringify([threadId, clientId]);
  if (key && (pendingWrites.has(key) || recentWrites.has(key))) {
    throw Object.assign(new Error("这条消息已提交，请刷新核对发送结果"), { status: 409, sendUnconfirmed: true });
  }
  return key;
}

async function submitWrite(threadId, clientId, write) {
  // Retain only IDs for recent accepted or uncertain requests. A known
  // rejection is safe to correct and retry, even on an already-created fork.
  const key = checkWriteKey(threadId, clientId);
  if (threadId) assertUniqueProvider(threadId);
  if (key) pendingWrites.add(key);
  let retain = true;
  let result;
  try {
    result = await write();
    // A collision discovered after dispatch must not release the idempotency key.
    assertUniqueProvider(threadId, true);
    return result;
  } catch (error) {
    if (result) MessageQueue.retainReceipt(error, (result.turn ?? result).id);
    retain = writeResultUnconfirmed(error);
    error.sendUnconfirmed = retain;
    throw error;
  } finally {
    if (key) {
      pendingWrites.delete(key);
      if (retain) recentWrites.add(key);
      if (recentWrites.size > 4096) recentWrites.delete(recentWrites.values().next().value);
    }
  }
}

function isImage(filePath) {
  return /\.(png|jpe?g|gif|webp|bmp|svg)$/i.test(filePath);
}

function sandboxPolicyFor(sandbox) {
  switch (sandbox) {
  case "danger-full-access":
    return { type: "dangerFullAccess" };
  case "read-only":
    return { type: "readOnly" };
  default:
    return { type: "workspaceWrite" };
  }
}

function authOk(req, url) {
  if (!config.authToken) return config.isLoopback;
  const header = req.headers.authorization;
  const queryToken = url.searchParams.get("token");
  return header === `Bearer ${config.authToken}` || queryToken === config.authToken;
}

function body(req) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    const limit = 1024 * 1024;
    let size = 0;
    req.on("data", (chunk) => {
      if (size > limit) return;
      const bytes = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
      size += bytes.length;
      if (size > limit) {
        chunks.length = 0;
        return reject(Object.assign(new Error("Request body too large"), { status: 413 }));
      }
      chunks.push(bytes);
    });
    req.on("end", () => {
      if (size > limit) return;
      if (!size) return resolve({});
      try {
        const value = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(Buffer.concat(chunks, size)));
        if (value && typeof value === "object" && !Array.isArray(value)) return resolve(value);
      } catch {}
      reject(Object.assign(new Error("Request body must be a JSON object"), { status: 400 }));
    });
    req.on("aborted", () => reject(Object.assign(new Error("Request aborted"), { status: 400 })));
    req.on("error", reject);
  });
}

async function imageBody(req) {
  const chunks = [];
  let size = 0;
  for await (const chunk of req) {
    size += chunk.length;
    if (size > MAX_IMAGE_BYTES) {
      const error = new Error("Image is larger than 10 MB");
      error.status = 413;
      throw error;
    }
    chunks.push(chunk);
  }
  return Buffer.concat(chunks);
}

export async function saveUploadedImage(data, contentType) {
  const formats = {
    "image/jpeg": { extension: "jpg", valid: data[0] === 0xff && data[1] === 0xd8 && data[2] === 0xff },
    "image/png": { extension: "png", valid: data.subarray(0, 8).equals(Buffer.from([137, 80, 78, 71, 13, 10, 26, 10])) },
    "image/webp": { extension: "webp", valid: data.toString("ascii", 0, 4) === "RIFF" && data.toString("ascii", 8, 12) === "WEBP" },
  };
  const format = formats[contentType];
  if (!format?.valid || data.length === 0 || data.length > MAX_IMAGE_BYTES) {
    const error = new Error("Only PNG, JPEG or WebP images up to 10 MB are supported");
    error.status = 415;
    throw error;
  }
  await fs.mkdir(UPLOAD_ROOT, { recursive: true, mode: 0o700 });
  const name = `${crypto.randomUUID()}.${format.extension}`;
  const filePath = path.join(UPLOAD_ROOT, name);
  await fs.writeFile(filePath, data, { mode: 0o600 });
  return { name, path: filePath, type: "file", size: data.length, selectable: true };
}

function getThreadId(message) {
  const params = message.params || {};
  return params.threadId || params.thread?.id || params.turn?.threadId || null;
}

function writeSse(res, event, data, id = null) {
  if (res.destroyed || res.writableEnded) return;
  // A stalled phone reconnects and reconciles history instead of retaining an
  // unbounded queue of token events in the controller.
  if (res.writableLength > 1024 * 1024) { res.destroy(); return; }
  res.write(`${id === null ? "" : `id: ${id}\n`}event: ${event}\ndata: ${JSON.stringify(data)}\n\n`);
}

function broadcastGlobal(event, data) {
  if (hasProviderConflict(data.threadId)) return;
  for (const res of globalSubscribers) {
    if (event !== "notification" || !res.cloudexMobile) writeSse(res, event, data);
  }
}

// A partial chain ends at an unlisted parent, or at a link that still
// points elsewhere (a cycle or an older snapshot of the chain). Until its
// root is confirmed, only matching turn/item pairs are unsafe to display.
function unverifiedRemoteOrigin(sources) {
  const root = sources?.[0];
  if (!root || config.historySource === "cli-local") return false;
  return remoteForkParents.has(root) ? remoteForkParents.get(root) !== null : !listedThread(root);
}

const imageSuffix = "-images";
function wasRemoved(threadId, turnId, id, type, sources = forkSources.get(threadId)) {
  if (!removedItems.size || id == null) return false;
  const sourceId = type === "imageArtifact" && typeof id === "string" && id.endsWith(imageSuffix)
    ? id.slice(0, -imageSuffix.length) : null;
  // Some older peers omit the turn on a removal or a later delta. A missing
  // turn cannot establish that a reused item ID belongs to a different turn.
  const matches = turns => turns && (turnId == null || turns.has(null) || turns.has(turnId));
  const hidden = key => {
    const items = removedItems.get(key);
    return items && (matches(items.get(id)) || (sourceId != null && matches(items.get(sourceId))));
  };
  if (hidden(threadId) || sources?.some(hidden)) return true;
  if (unverifiedRemoteOrigin(sources)) {
    for (const key of removedItems.keys()) if (hidden(key)) return true;
  }
  return false;
}

// A streamed prefix can predate a display decision. Remove it from replay,
// including earlier full snapshots and copies already seen on a fork.
function pruneReplay(threadId, history, removal) {
  let removedImageId;
  const includes = turn => turn?.items?.some(item => wasRemoved(threadId, turn.id, item?.id, item?.type));
  history.records = history.records.filter(record => {
    const { method, params } = record.message;
    const turnId = params?.turnId ?? params?.turn?.id;
    if (method === "item/removed") {
      if (!removal || params.itemId !== removal.itemId || turnId !== removal.turnId) return true;
      removedImageId ??= record.removedImageId;
      return false;
    }
    if (typeof removal?.itemId === "string" && (removal.turnId == null || turnId == null || removal.turnId === turnId)
        && params?.item?.type === "imageArtifact" && params.item.id === removal.itemId + imageSuffix) {
      removedImageId = params.item.id;
    }
    return !wasRemoved(threadId, turnId, params?.itemId)
      && !wasRemoved(threadId, turnId, params?.item?.id, params?.item?.type)
      && !includes(params?.turn) && !params?.thread?.turns?.some(includes);
  });
  history.bytes = history.records.reduce((sum, record) => sum + record.bytes, 0);
  return removedImageId;
}

// When the middle conversation was archived before Cloudex started it
// won't appear in the active directory. Ask only for that ID's parent link,
// with the same account and main-thread checks as other metadata reads.
async function completeRemoteLineage(parent, checkCurrent) {
  const revision = accountRevision;
  const seen = new Set();
  while (typeof parent === "string" && parent) {
    if (seen.has(parent)) return false;
    seen.add(parent);
    if (!remoteForkParents.has(parent)) {
      if (listedThread(parent)) return true;
      if (!metadataThreadId.test(parent) || seen.size > 64) return false;
      let found = false;
      for (const archived of latestThreadHierarchy.length ? [true, false] : [false, true]) {
        checkCurrent?.();
        const result = await client.request("thread/list", {
          includedThreadIds: [parent], currentAccountOnly: true, archived, sourceKinds: CODEX_SOURCE_KINDS, limit: 1,
        });
        checkCurrent?.();
        if (revision !== accountRevision) throw Object.assign(new Error("Account changed"), { status: 409 });
        const source = result?.data?.[0];
        if (!source) continue;
        assertMainThread(source, parent, revision);
        remoteForkParents.set(parent, source.forkedFromId || null);
        found = true;
        break;
      }
      if (!found) return false;
    }
    parent = remoteForkParents.get(parent);
  }
  return true;
}

function invalidateFork(id) {
  const history = eventHistory.get(id);
  if (!history && !subscribers.has(id)) return;
  if (history) pruneReplay(id, history);
  const notice = remember({ method: "history/changed", params: { threadId: id } });
  for (const res of subscribers.get(id) || []) writeThreadRecord(res, notice);
}

function registerFork(threadId, sources) {
  if (!sources?.length || !threadId || sources.includes(threadId)) return;
  const previous = forkSources.get(threadId);
  forkSources.delete(threadId);
  forkSources.set(threadId, sources);
  if (sources.some(id => !previous?.includes(id) && removedItems.has(id))
      || !previous && removedItems.size && unverifiedRemoteOrigin(sources)) invalidateFork(threadId);
  if (forkSources.size > 64) {
    for (const id of forkSources.keys()) {
      if (id !== threadId && !subscribers.has(id) && !eventHistory.has(id)) { forkSources.delete(id); break; }
    }
  }
}

function forkLineage(parent) {
  if (typeof parent !== "string" || !parent) return;
  const chain = new Set();
  while (parent && !chain.has(parent)) {
    chain.add(parent);
    const known = remoteForkParents.get(parent);
    if (!known) {
      const cached = forkSources.get(parent);
      if (cached) for (let i = cached.length - 1; i >= 0; i--) chain.add(cached[i]);
    }
    parent = known;
  }
  return [...chain].reverse();
}

function remember(message) {
  const threadId = getThreadId(message);
  if (!threadId) return null;
  const history = eventHistory.get(threadId) || { records: [], bytes: 0, truncated: false };
  let removedImageId;
  if (message.method === "item/removed") {
    const { itemId, turnId } = message.params;
    if (!removedItems.has(threadId)) removedItems.set(threadId, new Map());
    const hidden = removedItems.get(threadId);
    if (!hidden.has(itemId)) hidden.set(itemId, new Set());
    hidden.get(itemId).add(turnId ?? null);
    removedImageId = pruneReplay(threadId, history, message.params);
  }
  const record = { id: `${eventEpoch}:${++eventSequence}`, message, removedImageId, bytes: Buffer.byteLength(JSON.stringify(message)) };
  history.records.push(record);
  history.bytes += record.bytes;
  while (history.records.length > EVENT_HISTORY_LIMIT || history.bytes > EVENT_HISTORY_BYTES) {
    history.bytes -= history.records.shift().bytes;
    history.truncated = true;
  }
  eventHistory.delete(threadId);
  eventHistory.set(threadId, history);
  if (eventHistory.size > 32) eventHistory.delete(eventHistory.keys().next().value);
  return record;
}

function writeThreadRecord(res, { message, id, removedImageId }) {
  if (message.method === "history/changed") return writeSse(res, "history/changed", message.params, id);
  // Advance the replay cursor only after both removals have been delivered.
  if (removedImageId) writeSse(res, "notification", {
    method: "item/removed", params: { ...message.params, itemId: removedImageId, itemType: "imageArtifact" },
  });
  if (res.cloudexMobile) {
    const { method, params } = message;
    if (["item/commandExecution/outputDelta", "item/fileChange/outputDelta", "item/reasoning/textDelta"].includes(method)) return;
    if (params?.item) {
      const item = nativeItem(params.item, params.item.startedAtMs, params.item.completedAtMs);
      if (!item && params.item.type !== "subAgentActivity") return;
      if (item?.attachments?.length) {
        const { threadId, turnId, itemId, startedAtMs, completedAtMs } = params;
        message = { method, params: { threadId, turnId, itemId, startedAtMs, completedAtMs, item } };
      } else if (item) message = { ...message, params: { ...params, item } };
    } else if (params?.turn?.items) {
      const { items, ...turn } = params.turn;
      message = { ...message, params: { ...params, turn } };
    } else if (params?.thread?.turns) {
      const { turns, ...thread } = params.thread;
      message = { ...message, params: { ...params, thread } };
    }
  }
  writeSse(res, "notification", message, id);
  if (!res.cloudexMobile && message.method === "item/agentMessage/delta") {
    writeSse(res, "delta", { delta: message.params?.delta || "", raw: message }, id);
  }
}

function withMediaReferences(item) {
  if (item.type === "userMessage" && Array.isArray(item.content)) {
    return { ...item, content: item.content.map(part => {
      if (!["image", "input_image"].includes(part?.type) || typeof part.url !== "string" || !part.url.startsWith("data:image/")) return part;
      const [image] = inlineMedia.externalize([{ path: part.url }]);
      if (image.path === part.url) return part;
      const { url, ...metadata } = part;
      return { ...metadata, path: image.path, name: part.name || path.basename(image.path) };
    }) };
  }
  const artifact = item.attachments ? nativeItem(item) : imageArtifact(item);
  return artifact?.attachments ? { ...artifact, attachments: inlineMedia.externalize(artifact.attachments) } : item;
}

function invalidateThreadList() {
  pendingReadStates = null;
  archiveRevision++;
  latestProjectSnapshot = null;
  latestThreadSignature = "";
}

// Use the same projection for HTTP, live events and replay. A mismatched
// nested goal must never cross into another conversation's stream.
function threadGoal(threadId, goal) {
  if (!goal || goal.threadId !== threadId) return null;
  const { objective, status, tokensUsed, timeUsedSeconds, tokenBudget = null, createdAt, updatedAt } = goal;
  const count = value => Number.isSafeInteger(value) && value >= 0;
  if (typeof objective !== "string" || typeof status !== "string" || !status
    || ![tokensUsed, timeUsedSeconds, createdAt, updatedAt].every(count)
    || tokenBudget !== null && !count(tokenBudget)) return null;
  return { threadId, objective, status, tokensUsed, timeUsedSeconds, tokenBudget, createdAt, updatedAt };
}

// A temporary match on an unverified branch must not swallow the fork's
// own display decision. Only its own previously recorded removals count.
function recordHiddenItem(threadId, turnId, itemId, type) {
  if (!threadId || itemId == null || wasRemoved(threadId, turnId, itemId, type, null)) return;
  publish({ method: "item/removed", params: { threadId, turnId, itemId } });
}

function publish(message) {
  const threadId = getThreadId(message);
  const params = message.params;
  if (message.method === "thread/readState/changed") {
    if (!indexedThreadID.test(params?.threadId) || !threadReadState(params?.readState)) return;
    // Even unsubscribed clients receive notifications about private or archived
    // threads. Ask for a fresh intersection instead of disclosing these IDs.
    pendingReadStates = null;
    broadcastGlobal("readStates/changed", {});
    return;
  }
  if (message.method === "thread/goal/updated" || message.method === "thread/goal/cleared") {
    if (typeof params?.threadId !== "string" || !metadataThreadId.test(threadId)) return;
    const payload = { threadId };
    if (message.method === "thread/goal/updated") {
      payload.goal = threadGoal(threadId, params.goal);
      if (!payload.goal) return;
      if (typeof params.turnId === "string" || params.turnId === null) payload.turnId = params.turnId;
    }
    message = { method: message.method, params: payload };
  } else if (message.method === "turn/moderationMetadata") {
    // This opaque field is not an item or user-facing text.
    message = { method: message.method, params: { threadId, turnId: params?.turnId } };
  } else if (message.method === "item/removed") {
    const itemId = params?.itemId ?? params?.item?.id;
    if (typeof itemId !== "string" && !Number.isSafeInteger(itemId)) return;
    const turnId = typeof params?.turnId === "string" && params.turnId ? params.turnId : undefined;
    message = { method: message.method, params: { threadId, turnId, itemId } };
  } else {
    const id = params?.item?.id ?? params?.itemId;
    if (message.method === "thread/started") registerFork(threadId, forkLineage(params?.thread?.forkedFromId));
    if (isHiddenAgentMessage(params?.item)) {
      recordHiddenItem(threadId, params.turnId, id, params.item.type);
      return;
    }
    if (wasRemoved(threadId, params?.turnId, id, params?.item?.type)) return;
    if (params?.item) {
      const item = withMediaReferences(params.item);
      if (wasRemoved(threadId, params.turnId, item.id, item.type)) return;
      message = { ...message, params: { ...params, item } };
    } else if (params?.turn?.items || params?.thread?.turns) {
      // A snapshot may repeat the same tool image in several turns, with
      // the display decision attached only to its final copy. Reuse of an
      // ID for a different image is legitimate and must survive.
      const blockedImages = new Map();
      const turns = params.turn?.items ? [params.turn] : params.thread.turns;
      for (const turn of turns) {
        for (const item of turn.items || []) {
          if (!threadId || item?.id == null || !isHiddenAgentMessage(item)) continue;
          recordHiddenItem(threadId, turn.id, item.id, item.type);
          const artifact = item.type === "imageArtifact" ? item : imageArtifact(item);
          if (artifact?.attachments) {
            if (!blockedImages.has(artifact.id)) blockedImages.set(artifact.id, new Set());
            for (const image of artifact.attachments) if (image?.path) blockedImages.get(artifact.id).add(image.path);
          }
        }
      }
      const clean = turn => !turn.items ? turn : { ...turn,
        items: turn.items.filter(item => {
          if (!item || isHiddenAgentMessage(item) || wasRemoved(threadId, turn.id, item.id, item.type)) return false;
          if (!blockedImages.size) return true;
          const artifact = item.type === "imageArtifact" ? item : imageArtifact(item);
          const paths = blockedImages.get(artifact?.id);
          return !paths || !artifact.attachments?.some(image => paths.has(image?.path));
        }).map(withMediaReferences) };
      message = { ...message, params: params.turn?.items
        ? { ...params, turn: clean(params.turn) }
        : { ...params, thread: { ...params.thread, turns: params.thread.turns.map(clean) } } };
    }
  }
  if (threadId && ["turn/started", "turn/completed", "turn/failed", "turn/interrupted", "turn/cancelled", "turn/canceled", "thread/status/changed"].includes(message.method)) apiAgentStatusCache.delete(threadId);
  if (["thread/name/updated", "thread/archived", "thread/unarchived"].includes(message.method)) invalidateThreadList();
  if (message.method === "account/updated") {
    accountRevision++;
    broadcastGlobal("readStates/changed", { reset: true });
    if (directoryScope()) markSubmittedWritesUnconfirmed();
    resetSubagentCache();
    clearIndexedHistory();
    clearForkHistory();
    forkSources.clear();
    remoteForkParents.clear();
    clearMobileHistory();
    eventHistory.clear();
    removedItems.clear();
    historyAccount++;
    setDirectory([]);
    threadProviders.clear();
    invalidateThreadList();
    if (directoryScope()) {
      retireRemotePrompts();
      remoteDirectoryScope = crypto.randomUUID();
      broadcastGlobal("threads/changed", { reason: "account-reset", ...snapshotFromThreads([]) });
    }
    scheduleThreadSync("account-changed", 0);
  }
  const activity = message.params?.item;
  if (threadId && ["collabAgentToolCall", "subAgentActivity"].includes(activity?.type)) {
    observeSubagents(threadId, message.params);
    scheduleThreadSync("subagent-status");
  }
  const record = remember(message);
  if (message.method === "item/removed") {
    // A display decision can precede the corresponding rollout update. Notify
    // open forks without forwarding any payload from the source conversation.
    for (const [id, sources] of forkSources) {
      if (id === threadId || !sources.includes(threadId) && !unverifiedRemoteOrigin(sources)) continue;
      invalidateFork(id);
    }
  }
  const owned = ownedRunningThreads.get(threadId);
  if (threadId && message.method === "thread/archived") {
    if (owned && !owned.submitted) owned.archived = true;
    void messageQueue.pauseForArchive(threadId).catch(error => console.warn("Queue:", error.message));
  }
  if (threadId && message.method === "thread/status/changed" && ["idle", "systemError"].includes(message.params?.status?.type)) {
    resolveUnconfirmedWrite(threadId);
  }
  if (threadId && ["turn/completed", "turn/failed", "turn/interrupted", "turn/cancelled", "turn/canceled"].includes(message.method)) {
    const turnId = message.params?.turn?.id || message.params?.turnId;
    const status = message.params?.turn?.status || message.method.split("/")[1];
    // A replayed start/completion pair can belong to a previous turn. Only
    // the turn/start reply identifies which early completion is ours.
    if (turnId && owned?.turnId === turnId) {
      ownedRunningThreads.delete(threadId);
      scheduleThreadUnsubscribe(threadId);
    } else if (owned?.submitted && !owned.turnId && !owned.unconfirmed && turnId) {
      (owned.earlyTerminal ??= new Map()).set(turnId, status);
    } else if (!owned) {
      scheduleThreadUnsubscribe(threadId);
    }
    void messageQueue.finish(threadId, turnId, status).then(() => messageQueue.kick(threadId)).catch(error => console.warn("Queue:", error.message));
  }
  // Keep the global bus lossless so other local clients (including a CLI
  // bridge) can observe the same live tool progress as thread subscribers.
  broadcastGlobal("notification", message);
  if ([
    "thread/started",
    "thread/archived",
    "thread/unarchived",
    "thread/status/changed",
    "thread/metadata/updated",
    "thread/name/updated",
    "turn/started",
    "turn/completed",
    "turn/failed",
    "turn/interrupted",
    "turn/cancelled",
    "turn/canceled",
  ].includes(message.method)) {
    scheduleThreadSync(`notification:${message.method}`);
  }
  if (!threadId || !subscribers.has(threadId)) return;
  for (const res of subscribers.get(threadId)) writeThreadRecord(res, record);
}

client.on("notification", publish);

client.on("serverRequest", (message) => {
  // The peer can reuse an RPC ID after reconnecting, including for a different method.
  resolveServerRequest(String(message.id));
  if (message.params?.threadId) rememberProvider(message.params.threadId, "codex");
  if (["item/tool/requestUserInput", "tool/requestUserInput", "mcpServer/elicitation/request"].includes(message.method)) {
    const params = message.params || {};
    const fields = Object.entries(params.requestedSchema?.properties || {}).map(([key, value]) => {
      const schema = value && typeof value === "object" ? value : {};
      const options = schema.enum || schema.oneOf?.map((option) => option.const);
      return {
        key,
        title: schema.title || key,
        description: schema.description || null,
        type: typeof schema.type === "string" ? schema.type : "string",
        options: Array.isArray(options) ? options.filter((option) => typeof option === "string") : null,
        required: params.requestedSchema?.required?.includes(key) || false,
      };
    });
    const method = message.method === "tool/requestUserInput" ? "item/tool/requestUserInput" : message.method;
    const input = { ...params, id: String(message.id), method, fields, requestKey: crypto.randomUUID() };
    pendingInputs.set(input.id, { input, rpcId: message.id });
    broadcastGlobal("input/requested", input);
    return;
  }
  const approval = approvalFromRequest(message);
  if (!approval) return;
  pendingApprovals.set(approval.id, { approval, rpcId: message.id, requestParams: message.params || {} });
  console.log(`Cloudex approval requested: ${approval.method} (${approval.id})`);
  broadcastGlobal("approval/requested", approval);
});

client.on("notification", (message) => {
  if (message.method !== "serverRequest/resolved") return;
  const requestId = message.params?.requestId;
  if (requestId !== undefined) resolveServerRequest(String(requestId), message.params);
});

// No resolution was issued. Remove the old prompts without re-broadcasting
// the command or persisting a fictitious decision. In-flight uploads recheck
// the map entry before handing a response to the control socket.
function retireRemotePrompts() {
  if (directoryScope()) retireThreadStreams();
  for (const [kind, pending] of [["input", pendingInputs], ["approval", pendingApprovals]]) {
    for (const [id, request] of pending) {
      client.pendingServerRequests.delete(id);
      broadcastGlobal(kind + "/resolved", { id, requestKey: request[kind].requestKey });
    }
    pending.clear();
  }
}

function resolveServerRequest(id, params = {}) {
  const input = pendingInputs.get(id)?.input;
  const approval = pendingApprovals.get(id)?.approval;
  const request = input || approval;
  if (!request) return;
  if (params.threadId && request.threadId && params.threadId !== request.threadId) return;
  if (params.turnId && request.turnId && params.turnId !== request.turnId) return;
  if (input) {
    pendingInputs.delete(id);
    broadcastGlobal("input/resolved", { id, requestKey: input.requestKey, ...(input.threadId ? { threadId: input.threadId } : {}) });
    return;
  }
  pendingApprovals.delete(id);
  const decision = params.decision || params.response?.decision || params.result?.decision || null;
  const recorded = recordApprovalResolution(approval, decision).catch((error) => {
    console.error("Failed to persist approval history:", error.message);
  });
  broadcastGlobal("approval/resolved", {
    id,
    requestKey: approval.requestKey,
    threadId: params.threadId || approval.threadId || null,
    decision,
    approval: approval.redactedCommand ? { ...approval, command: approval.redactedCommand, commandActions: null } : approval,
  });
  return recorded;
}

client.on("ready", () => {
  broadcastGlobal("readStates/changed", {});
  if (directoryScope()) scheduleThreadSync("control-ready", 0);
});

client.on("disconnected", () => {
  pendingReadStates = null;
  accountRevision++;
  broadcastGlobal("readStates/changed", { reset: true });
  if (config.historySource !== "cli-local") {
    // Discard open remote pages immediately, but do not send a reset loop
    // while the proxy is retrying its initial handshake.
    const published = latestThreadHierarchy.length || latestProjectSnapshot || subscribers.size;
    retireRemotePrompts();
    remoteDirectoryScope = crypto.randomUUID();
    remoteForkParents.clear();
    eventHistory.clear();
    historyAccount++;
    setDirectory([]);
    threadProviders.clear();
    invalidateThreadList();
    if (published && directoryScope()) {
      broadcastGlobal("threads/changed", { reason: "control-disconnected", ...snapshotFromThreads([]) });
    }
  }
  resetSubagentCache();
  unsupportedThreadMethods.clear();
  markSubmittedWritesUnconfirmed();
  for (const id of pendingInputs.keys()) resolveServerRequest(id);
  for (const id of pendingApprovals.keys()) resolveServerRequest(id);
});

function markSubmittedWritesUnconfirmed() {
  for (const owned of ownedRunningThreads.values()) if (owned.submitted) owned.unconfirmed = true;
}

function resolveUnconfirmedWrite(threadId) {
  const owned = ownedRunningThreads.get(threadId);
  if (!owned?.unconfirmed) return;
  if (owned.turnId && client.getActiveTurn(threadId) === owned.turnId) client.clearActiveTurn(threadId);
  ownedRunningThreads.delete(threadId);
  scheduleThreadUnsubscribe(threadId);
}

export function scheduleThreadUnsubscribe(threadId, delay = 250) {
  if (!hasCodexProvider() || usesWindowsCliFallback() || ownedRunningThreads.has(threadId)) return;
  if (unsubscribeTimers.has(threadId)) clearTimeout(unsubscribeTimers.get(threadId));
  const scope = directoryScope();
  const shouldRelease = () => scope === directoryScope() && !ownedRunningThreads.has(threadId);
  const timer = setTimeout(() => {
    unsubscribeTimers.delete(threadId);
    if (shouldRelease()) {
      client.unsubscribeThread(threadId, shouldRelease).catch((error) =>
        console.warn(`Cloudex unsubscribe failed: ${error.message}`));
    }
  }, delay);
  unsubscribeTimers.set(threadId, timer);
}

function streamLeaseId(url) {
  const ids = url.searchParams.getAll("leaseId");
  if (!ids.length) return null;
  if (ids.length !== 1 || !/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(ids[0])) {
    throw Object.assign(new Error("Invalid stream lease ID"), { status: 422 });
  }
  return ids[0].toLowerCase();
}

export function renewThreadLease(threadId, delay, leaseId = null) {
  for (const res of subscribers.get(threadId) || []) {
    if (res.cloudexLease?.id === leaseId) res.cloudexLease.renew(delay);
  }
}

function retireThreadStreams() {
  // Detach before closing sockets. A delayed close must never unsubscribe the
  // same thread ID on the next connection. Global discovery stays connected.
  for (const timer of unsubscribeTimers.values()) clearTimeout(timer);
  unsubscribeTimers.clear();
  for (const [threadId, streams] of subscribers) {
    subscribers.delete(threadId);
    for (const res of streams) res.cloudexExpire();
  }
}

export function subscribe(threadId, res, leased = false, leaseId = null) {
  if (!subscribers.has(threadId)) subscribers.set(threadId, new Set());
  const streams = subscribers.get(threadId);
  streams.add(res);
  const keepAlive = setInterval(() => res.write(": keep-alive\n\n"), 15000);
  let timer;
  const cleanup = () => {
    if (!streams.delete(res)) return;
    clearInterval(keepAlive);
    clearTimeout(timer);
    delete res.cloudexLease;
    if (!streams.size && subscribers.get(threadId) === streams) {
      subscribers.delete(threadId);
      scheduleThreadUnsubscribe(threadId);
    }
  };
  res.once("close", cleanup);
  const expire = () => {
    cleanup();
    if (res.destroy) res.destroy();
    else res.end?.();
  };
  res.cloudexExpire = expire;
  if (leased) {
    // A reconnect can finish opening before the old socket reports close.
    if (leaseId) for (const previous of streams) {
      if (previous.cloudexLease?.id === leaseId) previous.cloudexLease.expire();
    }
    const renew = (delay = 20000) => {
      clearTimeout(timer);
      timer = setTimeout(expire, delay);
    };
    res.cloudexLease = { id: leaseId, renew, expire };
    renew();
  }
  return cleanup;
}

function subscribeGlobal(res) {
  globalSubscribers.add(res);
  const cleanup = () => globalSubscribers.delete(res);
  res.on("close", cleanup);
  return cleanup;
}

function replayEvents(threadId, res, cursor, uncertainSource = false) {
  const entry = eventHistory.get(threadId);
  const history = entry?.records || [];
  const cursorIndex = cursor ? history.findIndex(record => record.id === cursor) : -1;
  const resetRequired = uncertainSource || (cursor ? cursorIndex < 0 : Boolean(entry?.truncated));
  writeSse(res, "replay-start", { threadId, resumed: Boolean(cursor), resetRequired });
  const records = resetRequired ? [] : cursor ? history.slice(cursorIndex + 1) : history;
  for (const record of records) writeThreadRecord(res, record);
  if (resetRequired) writeSse(res, "history/changed", { threadId, reason: "replay-gap" });
  const latestEventId = history.at(-1)?.id || null;
  writeSse(res, "replay-complete", { threadId, resetRequired, latestEventId }, latestEventId);
}

async function fileListing(candidate) {
  const { path: dir, target } = await normalizeWorkspacePath(candidate);
  const entries = await fs.readdir(target, { withFileTypes: true });
  const data = await Promise.all(entries
    .filter((entry) => !entry.name.startsWith("."))
    .sort((a, b) => Number(b.isDirectory()) - Number(a.isDirectory()) || a.name.localeCompare(b.name))
    .map(async (entry) => {
      const filePath = path.join(dir, entry.name);
      const metadata = entry.isDirectory() ? null : await fs.lstat(path.join(target, entry.name));
      return {
        name: entry.name,
        path: filePath,
        type: entry.isDirectory() ? "directory" : "file",
        size: metadata?.size ?? null,
        modifiedAt: metadata?.mtime.toISOString() ?? null,
        selectable: true,
      };
    }));
  return { path: dir, entries: data };
}

async function runGit(cwd, args, { allowFailure = false } = {}) {
  try {
    return await execFile("git", args, {
      cwd,
      encoding: "utf8",
      maxBuffer: 32 * 1024 * 1024,
    });
  } catch (error) {
    if (allowFailure && (error.code === 1 || error.code === 128)) {
      return { stdout: error.stdout || "", stderr: error.stderr || "", code: error.code };
    }
    throw error;
  }
}

async function resolveReviewBase(gitRoot) {
  const candidates = [];
  try {
    const { stdout } = await runGit(gitRoot, ["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"]);
    if (stdout.trim()) candidates.push(stdout.trim());
  } catch {
    // Repositories without origin/HEAD are handled by the conventional names below.
  }
  candidates.push("origin/main", "origin/master");

  for (const candidate of [...new Set(candidates)]) {
    try {
      await runGit(gitRoot, ["rev-parse", "--verify", `${candidate}^{commit}`]);
      return candidate;
    } catch {
      // Try the next local origin ref.
    }
  }

  const error = new Error("未找到可用的 origin 分支");
  error.status = 409;
  throw error;
}

function parseGitNameStatus(value) {
  const tokens = value.split("\0").filter(Boolean);
  const records = [];
  for (let index = 0; index < tokens.length;) {
    const status = tokens[index++];
    if (!status) continue;
    if (status.startsWith("R") || status.startsWith("C")) {
      records.push({ status: status.startsWith("R") ? "renamed" : "copied", oldPath: tokens[index++], path: tokens[index++] });
    } else {
      const statusCode = status[0];
      records.push({
        status: statusCode === "A" ? "added" : statusCode === "D" ? "deleted" : "modified",
        oldPath: null,
        path: tokens[index++],
      });
    }
  }
  return records;
}

function parseUnifiedDiff(value) {
  const blocks = [];
  let current = null;
  let oldLine = 0;
  let newLine = 0;
  let inHunk = false;

  for (const rawLine of value.split("\n")) {
    if (rawLine.startsWith("diff --git ")) {
      if (current) blocks.push(current);
      current = { lines: [], binary: false };
      inHunk = false;
      continue;
    }
    if (!current) continue;
    if (rawLine.startsWith("Binary files ") || rawLine.startsWith("GIT binary patch")) {
      current.binary = true;
      continue;
    }
    const hunk = rawLine.match(/^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@/);
    if (hunk) {
      oldLine = Number(hunk[1]);
      newLine = Number(hunk[2]);
      inHunk = true;
      continue;
    }
    if (!inHunk || rawLine.startsWith("\\ No newline at end of file")) continue;
    const prefix = rawLine[0];
    if (prefix === "+") {
      current.lines.push({ kind: "addition", text: rawLine.slice(1), lineNumber: newLine++ });
    } else if (prefix === "-") {
      current.lines.push({ kind: "deletion", text: rawLine.slice(1), lineNumber: oldLine++ });
    } else if (prefix === " ") {
      current.lines.push({ kind: "context", text: rawLine.slice(1), lineNumber: newLine });
      oldLine += 1;
      newLine += 1;
    }
  }
  if (current) blocks.push(current);
  return blocks;
}

function countTextLines(value) {
  const lf = Buffer.isBuffer(value) ? 10 : "\n";
  let count = 0;
  for (let start = 0; start < value.length;) {
    count++;
    const end = value.indexOf(lf, start);
    if (end < 0) break;
    start = end + 1;
  }
  return count;
}

async function gitTextFileLineCount(gitRoot, base, relativePath) {
  const result = await runGit(gitRoot, ["show", base + ":" + relativePath], { allowFailure: true });
  if (result.code) return null;
  return countTextLines(result.stdout);
}

async function workspaceTextFileInfo(workspacePath, relativePath) {
  try {
    const file = path.resolve(workspacePath, relativePath);
    if (!isPathInside(workspacePath, file)) return null;
    const metadata = await fs.lstat(file);
    if (!metadata.isFile() || metadata.size > MAX_FILE_PREVIEW_BYTES) return null;
    const target = await fs.realpath(file);
    if (!isPathInside(workspacePath, target)) return null;
    const bytes = await fs.readFile(target, { flag: syncFs.constants.O_RDONLY | syncFs.constants.O_NOFOLLOW });
    return { lines: countTextLines(bytes), sha256: crypto.hash("sha256", bytes, "hex") };
  } catch {
    return null;
  }
}

async function projectReview(candidate) {
  const { path: directory, target: workspacePath } = await normalizeWorkspacePath(candidate);
  const metadata = await fs.stat(workspacePath);
  if (!metadata.isDirectory()) {
    const error = new Error("审阅路径必须是目录");
    error.status = 422;
    throw error;
  }

  const { stdout: rootOutput } = await runGit(workspacePath, ["rev-parse", "--show-toplevel"]);
  const gitRoot = path.resolve(rootOutput.trim());
  const base = await resolveReviewBase(gitRoot);
  const scope = path.relative(gitRoot, workspacePath);
  const scopeArgs = scope ? [scope] : [];
  const diffArgs = ["diff", "--no-ext-diff", "--no-color", "--find-renames", "--unified=3", base, "--", ...scopeArgs];
  const { stdout: nameStatusOutput } = await runGit(gitRoot, ["diff", "--name-status", "-z", "--find-renames", base, "--", ...scopeArgs]);
  const { stdout: diffOutput } = await runGit(gitRoot, diffArgs);
  const records = parseGitNameStatus(nameStatusOutput);
  const blocks = parseUnifiedDiff(diffOutput);

  const { stdout: untrackedOutput } = await runGit(gitRoot, ["ls-files", "--others", "--exclude-standard", "-z", "--", ...scopeArgs]);
  const untrackedPaths = untrackedOutput.split("\0").filter(Boolean);
  for (const relativePath of untrackedPaths) {
    const { stdout: untrackedDiff } = await runGit(gitRoot, ["diff", "--no-index", "--no-color", "--unified=3", "--", "/dev/null", relativePath], { allowFailure: true });
    const parsed = parseUnifiedDiff(untrackedDiff);
    records.push({ status: "added", oldPath: null, path: relativePath, untracked: true });
    blocks.push(parsed[0] || { lines: [], binary: false });
  }

  const files = await Promise.all(records.map(async (record, index) => {
    const block = blocks[index] || { lines: [], binary: false };
    const displayPath = path.relative(workspacePath, path.resolve(gitRoot, record.path)) || path.basename(record.path);
    const additions = block.lines.filter((line) => line.kind === "addition").length;
    const deletions = block.lines.filter((line) => line.kind === "deletion").length;
    const oldLineCount = block.binary || record.status === "added"
      ? (record.status === "added" && !record.untracked
        ? await gitTextFileLineCount(gitRoot, base, record.oldPath || record.path)
        : 0)
      : await gitTextFileLineCount(gitRoot, base, record.oldPath || record.path);
    const workingFile = block.binary || record.status === "deleted"
      ? null
      : await workspaceTextFileInfo(workspacePath, displayPath);
    return {
      path: displayPath,
      status: record.status,
      additions,
      deletions,
      binary: block.binary,
      oldLineCount,
      newLineCount: workingFile?.lines ?? null,
      newContentSHA256: workingFile?.sha256,
      lines: block.lines,
    };
  }));

  return { path: directory, base, files, generatedAt: Date.now() };
}

// Opening a phone starts the projects read and the SSE subscription together.
// Share the scan only while it is running. Settled pages are never reused.
const pendingThreadLists = new Map();
async function listAllThreads(archived = false, { fresh = false } = {}) {
  const revision = archiveRevision;
  const existing = pendingThreadLists.get(archived);
  if (!fresh && existing?.revision === revision) return existing.read;
  const read = listProviderThreads(archived, fresh).then(rows => {
    if (revision !== archiveRevision) return listAllThreads(archived);
    if (config.providers.length > 1) {
      for (const row of rows) rememberProvider(row.id, row.provider);
      // Keep known conflicts hidden even when a tool is temporarily offline.
      rows = rows.filter(row => !hasProviderConflict(row.id));
    }
    const threads = threadsWithHierarchy(rows).filter(thread => projectCwdForThread(thread) !== null);
    if (archived) {
      for (const thread of threads) {
        if (!metadataThreadId.test(thread.id)) {
          delete thread.archiveScope;
          continue;
        }
        if ((thread.provider || config.providers[0]) !== "codex" || thread.canAcceptDirectInput === false) continue;
        if (config.historySource !== "cli-local") thread.archiveScope = "codex";
        if (thread.archiveScope === "codex" && !supportsThreadMethod("thread/unarchive")) delete thread.archiveScope;
      }
    }
    if (!archived) setDirectory(threads);
    if (config.historySource !== "cli-local") {
      for (const thread of threads) {
        if ((thread.provider || config.providers[0]) === "codex" && typeof thread.forkedFromId === "string"
            && thread.forkedFromId && thread.forkedFromId !== thread.id) {
          remoteForkParents.set(thread.id, thread.forkedFromId);
        }
      }
      // A stream can precede the first project snapshot. Reconcile existing
      // replays after the entire directory has supplied its edges.
      for (const id of new Set([...subscribers.keys(), ...eventHistory.keys()])) {
        const parent = remoteForkParents.get(id);
        if (!parent) continue;
        registerFork(id, forkLineage(parent));
        if (subscribers.has(id) && !listedThread(parent) && !remoteForkParents.has(parent)) {
          const account = historyAccount;
          void completeRemoteLineage(parent).then(() => {
            if (account === historyAccount) registerFork(id, forkLineage(parent));
          }).catch(() => {});
        }
      }
    }
    return threads;
  });
  pendingThreadLists.set(archived, { revision, read });
  try { return await read; }
  finally {
    if (pendingThreadLists.get(archived)?.read === read) pendingThreadLists.delete(archived);
  }
}

const CODEX_SOURCE_KINDS = ["cli", "vscode", "exec", "appServer", "subAgent", "subAgentReview", "subAgentCompact", "subAgentThreadSpawn", "subAgentOther", "unknown"];
const SUBAGENT_SOURCE_KINDS = CODEX_SOURCE_KINDS.filter(source => source.startsWith("subAgent"));

const descendantCache = new Map();
let ancestorFilterUnsupported = false;

function resetSubagentCache() {
  descendantCache.clear();
  runtimeSubagentStates.clear();
  apiAgentStatusCache.clear();
  ancestorFilterUnsupported = false;
}

function observeSubagents(parentId, params) {
  const item = params.item;
  const activity = item.type === "subAgentActivity";
  const now = Date.now();
  const updatedAt = (params.completedAtMs ?? item.completedAtMs ?? params.startedAtMs ?? item.startedAtMs ?? now) / 1000;
  const states = runtimeSubagentStates.get(parentId) || new Map();
  const entries = activity ? [[item.agentThreadId, { status: item.kind }]] : Object.entries(item.agentsStates || {});
  for (const [id, value] of entries) {
    if (!id || id === parentId) continue;
    apiAgentStatusCache.delete(id);
    // "interacted" tells us to refresh, but does not say the agent is running.
    const next = nextAgentState(states.get(id), value?.status, updatedAt);
    if (next) states.set(id, { ...next, receivedAt: now });
  }
  if (states.size) runtimeSubagentStates.set(parentId, states);
  for (const [id, cached] of descendantCache) {
    if (id === parentId || cached.children?.some(child => child.id === parentId)) descendantCache.delete(id);
  }
}

function mergeSubagentActivity(threads) {
  if (!runtimeSubagentStates.size) return threads;
  const byId = new Map(threads.map(thread => [thread.id, thread]));
  const now = Date.now();
  for (const [parentId, states] of runtimeSubagentStates) {
    const parent = byId.get(parentId);
    for (const [id, state] of states) {
      if (now - state.receivedAt > 60_000) { states.delete(id); continue; }
      const child = byId.get(id);
      if (!parent || !child || threadRelationship(child).parentThreadId !== parentId) continue;
      const current = { status: threadAgentStatus(child), updatedAt: child._statusFromHistory
        ? child._agentStatusUpdatedAt || child.updatedAt || 0 : Math.max(child._agentStatusUpdatedAt || 0, child.updatedAt || 0) };
      // Compare at the peer's precision. A live or terminal child wins a tie,
      // but an older active snapshot must not discard a newer outcome.
      const receiptAt = Number.isInteger(current.updatedAt) ? Math.floor(state.updatedAt) : state.updatedAt;
      const observedChild = !child._statusFromHistory && (
        child.status?.type === "active" && ["pending", "active"].includes(state.status)
        || receiptAt === current.updatedAt && !["unknown", "pending"].includes(current.status));
      if (observedChild || !supersedesAgentState(state, current) || !supersedesAgentState(state, parent._subagentStates?.[id])) {
        states.delete(id);
        continue;
      }
      if (!child._statusFromHistory && ["active", "systemError"].includes(child.status?.type)) continue;
      parent._subagentStates = { ...parent._subagentStates, [id]: state };
    }
    if (!states.size) runtimeSubagentStates.delete(parentId);
  }
  return threads;
}

async function remoteDescendants(parent, archived, list) {
  if (ancestorFilterUnsupported) return [];
  const revision = threadSignature([parent]);
  const previous = descendantCache.get(parent.id);
  const active = parent.status?.type === "active" || previous?.children?.some(child => child.status?.type === "active");
  if (previous && previous.archived === archived && previous.revision === revision
      && (!previous.children || Date.now() - previous.loadedAt < (active ? 3000 : 120_000))) return previous.reading;
  const cached = { archived, revision };
  descendantCache.set(parent.id, cached);
  cached.reading = (async () => {
    try {
      const rows = await list(archived, SUBAGENT_SOURCE_KINDS, parent.id);
      rows.push(...await list(!archived, SUBAGENT_SOURCE_KINDS, parent.id));
      // Older peers can ignore the filter. Keep only explicit spawn chains
      // reaching this root, even when nested children are separately archived.
      const candidates = rows.filter(row => threadRelationship(row).isSubagent && row.id !== parent.id);
      const branch = threadsWithHierarchy([parent, ...candidates])[0]?.subagents || [];
      const ids = new Set(flattenThreads(branch).map(child => child.id));
      cached.children = candidates.filter(row => ids.has(row.id));
      cached.loadedAt = Date.now();
      return cached.children;
    } catch (error) {
      if (descendantCache.get(parent.id) !== cached) throw error;
      descendantCache.delete(parent.id);
      if ([-32601, -32602].includes(error.error?.code ?? error.code)) {
        ancestorFilterUnsupported = true;
        return [];
      }
      throw error;
    }
  })();
  return cached.reading;
}

function checkHistoryAccount(account) {
  if (account !== historyAccount) throw Object.assign(new Error("Account changed"), { status: 409 });
}

async function listCodexThreads(archived, fresh) {
  if (config.historySource === "cli-local") {
    return mergeSubagentActivity(await listCliThreads({ archived, fresh, includeSubagents: true, includeArchivedSubagents: true }));
  }
  const account = historyAccount;
  const list = async (archiveFilter, sourceKinds, ancestorThreadId) => {
    checkHistoryAccount(account);
    const threads = [];
    for await (const page of codexPages(client, "thread/list", {
      limit: 100, archived: archiveFilter, sortDirection: "desc", sortKey: "updated_at", currentAccountOnly: true,
      sourceKinds, ...(ancestorThreadId ? { ancestorThreadId } : {}),
    })) {
      checkHistoryAccount(account);
      threads.push(...page.data);
    }
    return threads;
  };
  // Completed child threads may be archived independently of their parent.
  const [current, otherChildren] = await Promise.all([
    list(archived, CODEX_SOURCE_KINDS), list(!archived, SUBAGENT_SOURCE_KINDS),
  ]);
  checkHistoryAccount(account);
  // A matching rollout on disk need not belong to the remote account.
  // Request untitled descendants from the same peer as the visible roots.
  const listed = [...otherChildren.filter(thread => threadRelationship(thread).isSubagent), ...current];
  const remoteRoots = threadsWithHierarchy(listed).filter(thread => thread.historyMode === "paginated"
    && projectCwdForThread(thread) !== null);
  const roots = new Set(remoteRoots.map(root => root.id));
  for (const [id, cached] of descendantCache) if (cached.archived === archived && !roots.has(id)) descendantCache.delete(id);
  const descendants = [];
  let rootIndex = 0;
  await Promise.all(Array.from({ length: Math.min(3, remoteRoots.length) }, async () => {
    while (rootIndex < remoteRoots.length) {
      const parent = remoteRoots[rootIndex++];
      descendants.push(...await remoteDescendants(parent, archived, list));
    }
  }));
  checkHistoryAccount(account);
  const merged = new Map(descendants.map(thread => [thread.id, { ...thread }]));
  for (const thread of listed) {
    // The ordinary list carries live status but can omit a spawned child's
    // parent. Only borrow an explicit edge for a row identified as a child.
    const ancestorRow = merged.get(thread.id);
    const relation = ancestorRow && threadRelationship(thread);
    const parent = relation?.isSubagent && !relation.parentThreadId && !thread.forkedFromId
      ? threadRelationship(ancestorRow).parentThreadId : null;
    merged.set(thread.id, parent ? { ...thread, parentThreadId: parent } : { ...thread });
  }
  const visibleChildren = flattenThreads(threadsWithHierarchy([...merged.values()])).filter(thread => thread.parentThreadId);
  const needsLifecycle = visibleChildren.filter(thread => ["unknown", "pending"].includes(thread.agentStatus) && thread.status?.type !== "active");
  // A child may start and finish again within a single updatedAt second.
  for (const thread of visibleChildren) {
    if (["active", "systemError"].includes(thread.status?.type)) apiAgentStatusCache.delete(thread.id);
  }
  let next = 0;
  await Promise.all(Array.from({ length: Math.min(4, needsLifecycle.length) }, async () => {
    while (next < needsLifecycle.length) {
      checkHistoryAccount(account);
      const summary = needsLifecycle[next++];
      const thread = merged.get(summary.id);
      const revision = `${thread.updatedAt || 0}:${thread.status?.type || ""}`;
      const now = Date.now();
      let cached = apiAgentStatusCache.get(thread.id);
      if (!cached || cached.revision !== revision || now >= cached.retryAt) {
        cached = { revision, retryAt: Infinity };
        cached.reading = client.request("thread/turns/list", { threadId: thread.id, limit: 1, sortDirection: "desc", itemsView: "notLoaded" })
          .then(result => {
            const status = threadAgentStatus({ turns: result.data || [] });
            // The idle notification can precede persistence of the final turn.
            if (status === "unknown") cached.retryAt = Date.now() + (result.data?.length ? 1000 : 5000);
            // A complete restart can fit between two idle snapshots in this
            // second. Recheck once after it ends, even if this RPC ran long.
            else if (thread.updatedAt === Math.floor(now / 1000)) cached.retryAt = (thread.updatedAt + 1) * 1000;
            return status;
          })
          .catch(() => { cached.retryAt = Date.now() + 30_000; return "unknown"; });
        apiAgentStatusCache.set(thread.id, cached);
      }
      thread.agentStatus = await cached.reading;
    }
  }));
  checkHistoryAccount(account);
  for (const id of apiAgentStatusCache.keys()) if (!merged.has(id)) apiAgentStatusCache.delete(id);
  return mergeSubagentActivity([...merged.values()]);
}

async function listProviderThreads(archived = false, fresh = false) {
  const load = name => name === "codex" ? listCodexThreads(archived, fresh) : cliProviders[name].listThreads({ archived });
  if (config.providers.length === 1) return load(config.providers[0]);
  return (await providerRows(load)).sort((left, right) => (right.updatedAt || 0) - (left.updatedAt || 0));
}

function visibleTurns(threadId, turns, sources = forkSources.get(threadId)) {
  if (!removedItems.size || !removedItems.has(threadId) && !sources?.some(id => removedItems.has(id))
      && !unverifiedRemoteOrigin(sources)) return turns;
  return turns.map(turn => ({ ...turn, items: (turn.items || []).filter(item =>
    !wasRemoved(threadId, turn.id, item.id, item.type, sources)) }));
}

// An archived import can invalidate a branch before the next live directory refresh.
function visibleSubagents(children) {
  if (!children?.length || config.providers.length === 1) return children || [];
  return children.filter(child => !hasProviderConflict(child.id)).map(child =>
    child.subagents?.length ? { ...child, subagents: visibleSubagents(child.subagents) } : child);
}

async function readThreadDetail(threadId, options = {}) {
  const account = historyAccount;
  const checkCurrent = () => {
    if (options.checkCurrent) options.checkCurrent();
    else checkHistoryAccount(account);
    assertUniqueProvider(threadId);
  };
  checkCurrent();
  const owned = ownedRunningThreads.get(threadId);
  const checkingWrite = owned?.unconfirmed;
  const provider = await providerForThread(threadId);
  checkCurrent();
  const fullDetail = provider !== "codex"
    ? await cliProviders[provider].readThread(threadId)
    : config.historySource === "cli-local"
    ? await readCliThreadById(threadId, options)
    : await readNativeThread(client, threadId, { ...options, checkCurrent });
  checkCurrent();
  rememberProvider(threadId, provider);
  if (checkingWrite && ownedRunningThreads.get(threadId) === owned) {
    // Persisted CLI history can lag an accepted write. Ask the live peer only
    // when opening a thread with an uncertain write, without a background poll.
    const live = config.historySource === "cli-local"
      ? await client.request("thread/read", { threadId, includeTurns: false }).catch(() => null)
      : fullDetail;
    checkCurrent();
    if (ownedRunningThreads.get(threadId) === owned && live?.thread?.id === threadId && ["idle", "systemError"].includes(live.thread.status?.type)) {
      resolveUnconfirmedWrite(threadId);
    }
  }
  const { turns, hasMoreBefore } = fullDetail.hasMoreBefore === undefined
    ? turnWindow(fullDetail.turns || [], options) : fullDetail;
  const parent = fullDetail.thread.forkedFromId ?? remoteForkParents.get(threadId);
  if (parent && provider === "codex" && config.historySource !== "cli-local") {
    checkCurrent();
    remoteForkParents.set(threadId, parent);
    if (removedItems.size || subscribers.has(threadId)) await completeRemoteLineage(parent, checkCurrent);
  }
  const merged = provider === "codex" ? await mergeApprovalHistory(threadId, turns) : turns;
  const known = listedThread(threadId);
  const localHierarchy = known || provider !== "codex" || config.historySource !== "cli-local" ? []
    : threadsWithHierarchy(await listCliThreads({ archived: null, includeSubagents: true }).catch(() => []));
  checkCurrent();
  const inheritedSources = fullDetail.inheritedSources?.length ? fullDetail.inheritedSources
    : forkLineage(parent) ?? forkSources.get(threadId);
  registerFork(threadId, inheritedSources);
  // Apply the latest restrictions after all asynchronous reads, before
  // materializing any media or computing the mobile history revision.
  const page = visibleTurns(threadId, merged, inheritedSources).map(turn =>
    ({ ...turn, items: (turn.items || []).map(withMediaReferences) }));
  const { turns: _allTurns, ...thread } = fullDetail.thread;
  if (inheritedSources?.length || removedItems.has(threadId) || fullDetail.visibilityRevision) {
    // Invalidate old pages even if the affected turn is outside the latest
    // window or a replay gap swallowed the removal while the phone was away.
    const scope = unverifiedRemoteOrigin(inheritedSources) ? [...removedItems.keys()] : [...inheritedSources || [], threadId];
    const hidden = scope.map(id =>
      Array.from(removedItems.get(id) || [], ([item, turns]) => [item, [...turns]]));
    thread.inheritedRevision = crypto.hash("sha256",
      JSON.stringify([fullDetail.historyBase, fullDetail.visibilityRevision, hidden]), "base64url");
  }
  const summary = known || flattenThreads(localHierarchy).find(summary => summary.id === threadId);
  const { isSubagent, ...relationship } = threadRelationship({ ...summary, ...thread,
    parentThreadId: threadRelationship(thread).parentThreadId ?? summary?.parentThreadId });
  const ownStatus = isSubagent && threadAgentStatus(fullDetail.thread, fullDetail.latestTurnStatus);
  // Only the exact rollout revision can inherit a parent-reported terminal state.
  const useKnownAgentStatus = isSubagent && summary && !["unknown", "pending"].includes(summary.agentStatus)
    && (thread._statusFromHistory && thread.syncRevision
      ? summary.syncRevision === thread.syncRevision && summary.status?.type === "idle"
      : thread.status?.type !== "active" && summary.status?.type === thread.status?.type
        && (summary.updatedAt || 0) >= (thread.updatedAt || 0)
        && (ownStatus === "unknown" || summary.agentStatus === "closed" || summary.updatedAt > thread.updatedAt));
  if (useKnownAgentStatus && thread.status?.type === "active") thread.status = summary.status;
  delete thread._subagentStates;
  delete thread._agentStatusUpdatedAt;
  delete thread._statusFromHistory;
  return {
    thread: { ...thread, ...relationship,
      ...(isSubagent ? { canAcceptDirectInput: false, agentStatus: useKnownAgentStatus ? summary.agentStatus : ownStatus } : {}),
      subagents: visibleSubagents(summary?.subagents),
    },
    turns: page,
    hasMoreBefore,
    nextBefore: hasMoreBefore ? fullDetail.nextBefore || page[0]?.id || null : null,
  };
}

function itemText(item) {
  const contentText = (item.content || []).map((part) => part.text || part.value || "").join("");
  return String(item.type === "userMessage" ? contentText : (item.text || contentText)).trim();
}

function normalizedSearchTerm(query) {
  return query?.trim().replace(/\s+/g, " ").toLocaleLowerCase() || "";
}

function messageSearchOptions(term, res) {
  const account = historyAccount;
  function checkCurrent() {
    checkHistoryAccount(account);
    if (res.destroyed || res.writableEnded) throw Object.assign(new Error("Search canceled"), { status: 409 });
  }
  if (!term || config.historySource === "cli-local") return { messagesOnly: true, checkCurrent };
  // Codex searches literal whitespace. Any true match must also contain the
  // longest word, even when the source includes extra spaces or line breaks.
  const word = term.split(" ").reduce((a, b) => a.length >= b.length ? a : b);
  function needsItems(thread, turn) {
    if (turn.status !== "completed" || !Array.isArray(turn.items)) return true;
    const final = turn.items[finalAnswerIndex(turn.items, turn.status)];
    // A native plan can be the visible answer without appearing in the
    // summary. A withdrawn final message can also reveal an earlier answer.
    if (final?.type !== "agentMessage" || final.phase !== "final_answer" || isHiddenAgentMessage(final)
        || removedItems.size && wasRemoved(thread.id, turn.id, final.id, final.type, forkLineage(thread.forkedFromId))) return true;
    return turn.items.some(item => (item.type === "userMessage" || item === final)
      && normalizedSearchTerm(itemText(item)).includes(term));
  }
  return { messagesOnly: true, checkCurrent, search: { term: word, needsItems } };
}

// Keep compact pages, global search and direct jumps in sync with CloudexTurn.
// A stopped turn may contain progress notes but no user-visible answer.
function finalAnswerIndex(items, status) {
  const explicit = items.findLastIndex(item =>
    item.type === "plan" || item.type === "agentMessage" && item.phase === "final_answer");
  if (explicit >= 0) return explicit;
  const stopped = ["failed", "interrupted", "aborted", "cancelled", "canceled"].includes(status);
  return items.findLastIndex(item => item.type === "agentMessage" && (!stopped || item.phase !== "commentary"));
}

// Directory results keep the question and answer together. Global search
// receives the full messages and ranks matching items individually.
function searchableConversationMessages(turns = [], directoryTerm = null) {
  const data = [];
  for (const turn of turns) {
    const start = data.length;
    const items = turn.items || [];
    const seen = new Set();
    const finalAgentIndex = finalAnswerIndex(items, turn.status);
    items.forEach((item, index) => {
      if (item.type !== "userMessage" && index !== finalAgentIndex) return;
      const text = itemText(item);
      if (!text || item.id && seen.has(item.id)) return;
      if (item.id) seen.add(item.id);
      data.push({
        id: item.id || `${turn.id}-${item.type}-${index}`,
        turnId: turn.id,
        role: item.type === "userMessage" ? "user" : "assistant",
        text: text.replace(/\s+/g, " "),
        createdAt: item.createdAt || turn.startedAt || null,
      });
    });
    if (directoryTerm === null) continue;
    let matched = !directoryTerm;
    for (let i = start; i < data.length; i++) {
      const item = data[i];
      const snippet = directoryTerm ? searchSnippet(item.text, directoryTerm) : null;
      if (snippet) matched = true;
      item.text = snippet ?? messagePreview(item.text);
    }
    if (!matched) data.length = start;
  }
  return data;
}

function messagePreview(text) {
  return text.slice(0, 240).replace(/[\uD800-\uDBFF]$/, "").toWellFormed();
}

function searchSnippet(normalized, query) {
  const index = normalized.toLocaleLowerCase().indexOf(query);
  if (index < 0) return null;
  const start = Math.max(0, index - 70);
  const end = Math.min(normalized.length, index + query.length + 110);
  const match = normalized.slice(start, end).replace(/^[\uDC00-\uDFFF]|[\uD800-\uDBFF]$/g, "");
  return `${start > 0 ? "…" : ""}${match}${end < normalized.length ? "…" : ""}`;
}

async function searchConversationMessages(query, res) {
  const trimmed = normalizedSearchTerm(query);
  if (!trimmed) return [];
  const options = messageSearchOptions(trimmed, res);
  options.checkCurrent();
  const threads = await listAllThreads(false).finally(options.checkCurrent);
  const results = new Array(threads.length);
  const sources = new Map();
  const readLocalMessages = hasCodexProvider() && config.historySource === "cli-local" ? await cliMessageReader((id, turns, inherited) => {
    if (inherited?.length) sources.set(id, inherited);
    return visibleTurns(id, turns, inherited);
  }) : null;
  let next = 0;
  let count = 0;
  // Background search must leave disk capacity for opening the selected chat.
  await Promise.all(Array.from({ length: Math.min(2, threads.length) }, async () => {
    while (next < threads.length && count < 500) {
      options.checkCurrent();
      const index = next++;
      const thread = threads[index];
      try {
        const turns = readLocalMessages && (!thread.provider || thread.provider === "codex")
          ? await readLocalMessages(thread.id)
          : (await readThreadDetail(thread.id, options)).turns;
        options.checkCurrent();
        if (!sources.has(thread.id) && forkSources.has(thread.id)) sources.set(thread.id, forkSources.get(thread.id));
        results[index] = searchableConversationMessages(turns).flatMap((item) => {
          const snippet = searchSnippet(item.text, trimmed);
          if (!snippet) return [];
          return [{
            id: `${thread.id}:${item.turnId}:${item.id}`,
            threadId: thread.id,
            messageId: item.id,
            turnId: item.turnId,
            role: item.role,
            text: messagePreview(item.text),
            snippet,
            createdAt: item.createdAt,
          }];
        });
        count += results[index].length;
      } catch {
        options.checkCurrent();
        results[index] = [];
      }
    }
  }));
  options.checkCurrent();
  // Later reads may have overlapped a removal or import affecting an earlier match.
  return results.flat().filter(item => !hasProviderConflict(item.threadId)
    && !wasRemoved(item.threadId, item.turnId, item.messageId, undefined, sources.get(item.threadId))).slice(0, 500);
}

// Keep revisions opaque even for short, guessable commands. A controller
// restart can safely invalidate a previously expanded copy.
const processRevisionKey = crypto.randomBytes(32);

function compactTurn({ omitted = 0, processRevision: _revision, ...turn }, includeChanges) {
  const items = turn.items || [];
  // An active turn has no stable "final" item yet. Compacting it to the last
  // assistant message makes a relaunched client lose all earlier commentary
  // and tool executions from the same task. Keep the active turn complete;
  // completed turns still use the lightweight representation below.
  if (turn.status === "inProgress") {
    return {
      ...turn,
      items,
      itemsView: "full",
      processItemCount: 0,
      detailsLoaded: true,
    };
  }
  const finalAgentIndex = finalAnswerIndex(items, turn.status);
  let processHash;
  const visibleItems = items.filter((item, index) => {
    const visible = item.type === "userMessage" || index === finalAgentIndex || item.attachments?.length
      || item.activity === "approval" || ["failed", "declined"].includes(item.status) || Boolean(item.exitCode)
      || (includeChanges && item.diff?.length) || (item.type === "agentMessage" && /\][(:]/.test(item.text));
    // A count alone cannot identify items skipped by the history source.
    if (!visible && !omitted) {
      processHash ??= crypto.createHmac("sha256", processRevisionKey);
      processHash.update(JSON.stringify([index, item]));
    }
    return visible;
  });
  const processItemCount = omitted + Math.max(0, items.length - visibleItems.length);
  return {
    ...turn,
    items: visibleItems,
    processItemCount,
    ...(processHash ? { processRevision: processHash.digest("base64url").slice(0, 22) } : {}),
    detailsLoaded: processItemCount === 0,
  };
}

function compactThreadDetail(detail, includeChanges) {
  return {
    thread: detail.thread,
    turns: (detail.turns || []).map(turn => compactTurn(turn, includeChanges)),
    hasMoreBefore: detail.hasMoreBefore,
    nextBefore: detail.nextBefore,
  };
}

const NO_PROJECT_CWD = "未指定项目目录";
const temporaryRoots = [os.tmpdir(), ...(process.platform === "darwin" ? ["/tmp"] : [])]
  .flatMap((root) => {
    try { return [path.resolve(root), syncFs.realpathSync(root)]; }
    catch { return [path.resolve(root)]; }
  });

function projectCwdForThread(thread) {
  const cwd = String(thread.cwd || "").trim();
  if (!cwd || cwd === NO_PROJECT_CWD) return NO_PROJECT_CWD;

  const resolved = path.resolve(cwd);
  const home = path.resolve(os.homedir());
  const codexScratchRoot = path.join(home, "Documents", "Codex");
  const codexStateRoot = path.join(home, ".codex");
  const applicationSupportRoot = path.join(home, "Library", "Application Support");
  const isInside = (root) => {
    const relative = path.relative(root, resolved);
    return relative === "" || (!relative.startsWith("..") && !path.isAbsolute(relative));
  };

  if (temporaryRoots.some(isInside)) return null;

  // Noninteractive helper runs can be labelled thread_source=user by Codex.
  // Runtime workspaces identify these; image-prefixed prompts alone do not.
  const isCodexExec = (!thread.provider || thread.provider === "codex")
    && ["exec", "codex_exec"].includes(thread.source);
  if (isCodexExec && (isInside(path.join(codexStateRoot, "pet-runs"))
    || (process.platform === "darwin" && isInside(applicationSupportRoot)))) return null;

  // Codex creates dated scratch directories when a conversation is started
  // without choosing a project. Their final path component looks like a
  // project name (for example bh-w or token-api-api), but it is not one.
  if (resolved === home || isInside(codexScratchRoot) || isInside(codexStateRoot)
    || (process.platform === "darwin" && isInside(applicationSupportRoot))) {
    return NO_PROJECT_CWD;
  }
  return cwd;
}

export function projectsFromThreads(threads) {
  const projects = new Map();
  for (const thread of threadsWithHierarchy(threads)) {
    const cwd = projectCwdForThread(thread);
    if (cwd === null) continue;
    if (!projects.has(cwd)) {
      projects.set(cwd, {
        id: cwd,
        name: cwd === NO_PROJECT_CWD ? "无项目" : path.basename(cwd) || cwd,
        cwd,
        threads: [],
        updatedAt: thread.updatedAt || thread.createdAt || 0,
      });
    }
    const project = projects.get(cwd);
    project.threads.push(thread);
    project.updatedAt = Math.max(project.updatedAt, thread.updatedAt || thread.createdAt || 0);
  }
  return [...projects.values()].sort((a, b) => b.updatedAt - a.updatedAt);
}

function visibleThreadCount(projects) {
  return projects.reduce((count, project) => count + project.threads.length, 0);
}

function projectRootsFromThreads(threads) {
  return projectsFromThreads(threads)
    .map((project) => project.cwd)
    .filter((cwd) => cwd && cwd !== NO_PROJECT_CWD)
    .map((cwd) => path.resolve(cwd));
}

async function normalizeWorkspacePath(candidate, { threadCwd = false } = {}) {
  const requested = path.resolve(candidate || config.defaultCwd);
  const roots = [...config.fileRoots];
  const inside = root => isPathInside(root, requested);
  if (!threadCwd) {
    if (isUploadedImagePath(requested)) roots.push(UPLOAD_ROOT);
    if (path.dirname(requested) === INLINE_MEDIA_ROOT
        && /^[a-f0-9]{64}\.(png|jpg|gif|webp)$/.test(path.basename(requested))) roots.push(INLINE_MEDIA_ROOT);
    if (!roots.some(inside)) {
      for (const { cwd } of latestProjectSnapshot?.projects || []) {
        if (cwd && cwd !== NO_PROJECT_CWD) roots.push(cwd);
      }
    }
  }
  const loadProjects = async () => {
    const threads = await listAllThreads(false);
    if (!threadCwd) return projectRootsFromThreads(threads);
    // A new conversation outside FILE_ROOTS can only reuse an exact project cwd.
    return threads.some(thread => thread.cwd && path.resolve(thread.cwd) === requested) ? [requested] : [];
  };
  const needsProjects = !roots.some(inside);
  if (needsProjects) roots.push(...await loadProjects());
  normalizeAllowedPath(requested, { roots });
  await inlineMedia.wait(requested);
  const target = await fs.realpath(requested);
  if (target === requested) return { path: requested, target };

  // Resolve the matching root first. On macOS even ordinary /var paths are
  // aliases, and opening one file should not stat every project on the host.
  const under = async values => {
    for (const root of values) {
      const realRoot = await fs.realpath(root).catch(() => null);
      if (realRoot && isPathInside(realRoot, target)) {
        return { path: path.resolve(root, path.relative(realRoot, target)), target };
      }
    }
  };
  const verified = await under(roots.filter(inside)) || await under(roots.filter(root => !inside(root)))
    || (!needsProjects && await under(await loadProjects()));
  if (!verified) throw Object.assign(new Error("File target is outside allowed file roots"), { status: 403 });
  return verified;
}

function isUploadedImagePath(candidate) {
  const resolved = path.resolve(candidate);
  return isPathInside(UPLOAD_ROOT, resolved)
    && /^[0-9a-f-]{36}\.(png|jpg|webp)$/.test(path.basename(resolved));
}

function threadSignature(threads) {
  return JSON.stringify(flattenThreads(threads).map((thread) => ({
    id: thread.id,
    cwd: thread.cwd || "",
    name: thread.name || "",
    preview: thread.preview || "",
    updatedAt: thread.updatedAt || 0,
    syncRevision: thread.syncRevision || "",
    model: thread.model || "",
    modelProvider: thread.modelProvider || "",
    reasoningEffort: thread.reasoningEffort || "",
    isPinned: Boolean(thread.isPinned),
    recencyAt: thread.recencyAt || 0,
    canAcceptDirectInput: thread.canAcceptDirectInput ?? null,
    status: thread.status?.type || "",
    activeFlags: thread.status?.activeFlags || [],
    parentThreadId: thread.parentThreadId || null,
    agentStatus: thread.agentStatus || "",
    agentNickname: thread.agentNickname || "",
    agentRole: thread.agentRole || "",
    agentPath: thread.agentPath || "",
  })));
}

function snapshotFromThreads(threads) {
  const projects = projectsFromThreads(threads);
  return {
    generatedAt: Date.now(),
    directoryScope: directoryScope(),
    projects,
    total: visibleThreadCount(projects),
  };
}

function scheduleThreadSync(reason, delay = changeBatchMs) {
  // Standalone per-thread streams receive their own notifications. They
  // have no consumer for a global list scan when background sync is off.
  if (!syncInterval && !globalSubscribers.size) return;
  // A pending metadata scan must not hold up a connection or a new turn.
  const now = performance.now();
  const due = delay ? Math.max(now + delay, nextListScan) : now;
  if (syncTimer && syncDueAt <= due) return;
  clearTimeout(syncTimer);
  syncDueAt = due;
  syncTimer = setTimeout(() => {
    syncTimer = null;
    if (!syncInterval && !globalSubscribers.size) return;
    syncThreads(reason).catch((error) => console.warn(`Cloudex sync failed: ${error.message}`));
  }, Math.ceil(due - now));
}

async function syncThreads(reason = "manual") {
  if (syncInFlight) {
    syncAgainReason = reason;
    return;
  }
  syncInFlight = true;
  nextListScan = performance.now() + minRefreshIntervalMs;
  try {
    void messageQueue.tick().catch(error => console.warn("Queue:", error.message));
    const revision = archiveRevision;
    const threads = await listAllThreads(false);
    if (revision !== archiveRevision) {
      syncAgainReason = "thread-archived";
      return;
    }
    const signature = threadSignature(threads);
    if (signature !== latestThreadSignature) {
      latestThreadSignature = signature;
      latestProjectSnapshot = snapshotFromThreads(threads);
      broadcastGlobal("threads/changed", { reason, ...latestProjectSnapshot });
    }
  } finally {
    syncInFlight = false;
    if (syncAgainReason) {
      const nextReason = syncAgainReason;
      syncAgainReason = null;
      scheduleThreadSync(nextReason);
    }
  }
}

export function notifyHistoryChanged(file) {
  if (file && ["session_index.jsonl", "archived-cli-threads.json"].includes(path.basename(file))) invalidateThreadList();
  const threadId = file ? threadIdFromPath(file) : null;
  for (const id of subscribers.keys()) {
    if (!threadId || id === threadId || forkSources.get(id)?.includes(threadId)) changedHistoryThreads.add(id);
  }
  if (changedHistoryThreads.size && !historyChangeTimer) historyChangeTimer = setTimeout(() => {
    historyChangeTimer = null;
    nextHistoryNotice = performance.now() + minRefreshIntervalMs;
    for (const id of changedHistoryThreads) {
      for (const res of subscribers.get(id) || []) writeSse(res, "history/changed", { threadId: id });
    }
    changedHistoryThreads.clear();
  }, Math.max(changeBatchMs, Math.ceil(nextHistoryNotice - performance.now())));
  scheduleThreadSync("session-changed");
}

function startThreadSync() {
  if (hasCodexProvider() && config.historySource === "cli-local") {
    stopWatchingSessions = watchCliSessions(notifyHistoryChanged, {
      onMetadataChange: () => scheduleThreadSync("metadata-changed", 180),
      getObservedThreadIds: () => [
        ...observedThreadIds((latestProjectSnapshot?.projects || []).flatMap(project => project.threads || []), subscribers.keys()),
        ...[...subscribers.keys()].flatMap(id => forkSources.get(id) || []),
      ],
    });
  }
  syncInterval = setInterval(() => scheduleThreadSync("poll", 0), 3000);
  scheduleThreadSync("startup", 0);
}

function stopThreadSync() {
  stopWatchingSessions?.();
  stopWatchingSessions = null;
  if (syncTimer) clearTimeout(syncTimer);
  if (syncInterval) clearInterval(syncInterval);
  syncTimer = null;
  syncInterval = null;
  clearTimeout(historyChangeTimer);
  historyChangeTimer = null;
  changedHistoryThreads.clear();
}

async function inputFrom(bodyData, { preserveWhitespace = false } = {}) {
  const rawMessage = typeof bodyData.message === "string" ? bodyData.message : "";
  const message = preserveWhitespace ? rawMessage : rawMessage.trim();
  if (bodyData.message != null && typeof bodyData.message !== "string") {
    throw Object.assign(new Error("message must be a string"), { status: 422 });
  }
  if (bodyData.files != null && !Array.isArray(bodyData.files)) {
    throw Object.assign(new Error("files must be an array"), { status: 422 });
  }
  if (!message.trim() && !bodyData.files?.length) {
    const error = new Error("message is required");
    error.status = 422;
    throw error;
  }
  const input = message.trim() ? [{ type: "text", text: message }] : [];
  for (const file of bodyData.files || []) {
    const candidate = typeof file === "string" ? file : file?.url || file?.path;
    if (typeof candidate !== "string" || !candidate.trim()) {
      throw Object.assign(new Error("Attachment path or image URL is required"), { status: 422 });
    }
    if (/^(?:https?:\/\/|data:)/i.test(candidate)) {
      let valid = /^data:image\/(?:png|jpe?g|gif|webp|bmp);base64,[A-Za-z0-9+/=\s]+$/i.test(candidate);
      if (/^https?:\/\//i.test(candidate)) {
        try { const url = new URL(candidate); valid = Boolean(url.hostname) && !url.username && !url.password; } catch { /* Invalid URL. */ }
      }
      if (!valid || file?.kind !== "image") {
        throw Object.assign(new Error("Only image attachments support HTTP(S) or image data URLs"), { status: 422 });
      }
      input.push({ type: "image", url: candidate });
      continue;
    }
    let filePath;
    try {
      const file = await normalizeWorkspacePath(candidate);
      const metadata = await fs.stat(file.target);
      if (!metadata.isFile()) throw Object.assign(new Error("Attachment path is not a file"), { status: 422 });
      filePath = file.path;
    } catch (error) {
      if (["ENOENT", "ENOTDIR"].includes(error.code)) throw Object.assign(new Error("Attachment is no longer available"), { status: 422 });
      throw error;
    }
    if (isImage(filePath)) input.push({ type: "localImage", path: filePath });
    else {
      if (input[0]?.type !== "text") input.unshift({ type: "text", text: "" });
      input[0].text += `${input[0].text ? "\n\n" : ""}[Attached local file: ${filePath}]`;
    }
  }
  return input;
}

async function collaborationFor(data) {
  if (!data.collaborationMode) return {};
  const modes = await client.request("collaborationMode/list", {});
  return collaborationModeParams(data, modes.data || []);
}

function assertWritableThread(thread, expectedId) {
  if (expectedId !== undefined && thread?.id !== expectedId) {
    throw Object.assign(new Error("Thread identity changed"), { status: 409 });
  }
  if (isInternalThread(thread) || thread.canAcceptDirectInput === false || threadRelationship(thread).isSubagent) {
    throw Object.assign(new Error("Subagent conversations are read-only"), { status: 403 });
  }
}

async function writableThread(threadId, { live = false } = {}) {
  if (await providerForThread(threadId) !== "codex") return null;
  const known = listedThread(threadId);
  if (known) assertWritableThread(known);
  const windows = usesWindowsCliFallback();
  if (windows || config.historySource === "cli-local") {
    const local = await readCliThreadById(threadId, { includeTurns: false }).catch(error => {
      if (error.status !== 404 || windows) throw error;
      return null;
    });
    if (local) {
      assertWritableThread(local.thread);
      if (windows || !live && config.historySource === "cli-local") return local.thread;
    }
  }
  const result = await client.request("thread/read", { threadId, includeTurns: false });
  const thread = result?.thread || result;
  assertWritableThread(thread, threadId);
  return thread;
}

function assertMainThread(source, threadId, revision) {
  if (revision !== accountRevision || source?.id !== threadId) throw Object.assign(new Error("Thread identity changed"), { status: 409 });
  if (isInternalThread(source) || threadRelationship(source).isSubagent || projectCwdForThread(source) === null) {
    throw Object.assign(new Error("A visible main conversation is required"), { status: 403 });
  }
}

// thread/read can still resolve a detached rollout. includedThreadIds checks
// current account visibility and archive state without hydrating its history.
async function indexedMainThread(threadId, revision, archived = false) {
  const page = await client.request("thread/list", {
    includedThreadIds: [threadId], currentAccountOnly: true, archived, sourceKinds: CODEX_SOURCE_KINDS, limit: 1,
  });
  const source = page?.data?.[0];
  assertMainThread(source, threadId, revision);
  return source;
}

// A readable rollout may have been archived by another device. Verify the
// destination again when a paused queue resumes and before claiming a writer.
async function verifyQueueDestination(threadId, scope, retry = true) {
  checkDirectoryScope(scope);
  const revision = accountRevision, visibility = archiveRevision;
  const provider = await providerForThread(threadId, true);
  const thread = provider !== "codex" ? (await cliProviders[provider].readThread(threadId)).thread
    : scope ? await indexedMainThread(threadId, revision)
    : (await readCliThreadById(threadId, { includeTurns: false, requireUnarchived: true })).thread;
  checkDirectoryScope(scope);
  assertWritableThread(thread, threadId);
  // An unrelated rename also invalidates the directory. Only redo this read.
  if (retry && visibility !== archiveRevision && revision === accountRevision) {
    return verifyQueueDestination(threadId, scope, false);
  }
  if (thread.archiveScope || archivingThreads.has(threadId) || visibility !== archiveRevision) {
    throw Object.assign(new Error("会话归档状态已变化，请刷新后再继续队列"), { status: 409 });
  }
}

async function writeThreadMetadata(method, threadId, revision, fields) {
  if (!supportsThreadMethod(method)) throw Object.assign(new Error("Codex does not support " + method), { status: 501 });
  assertMainThread(await writableThread(threadId, { live: true }), threadId, revision);
  assertWritableThread(await indexedMainThread(threadId, revision, method === "thread/unarchive"));
  const result = await submitWrite(threadId, null, () => requestThreadMethod(method, { threadId, ...fields }, revision));
  if (!result || typeof result !== "object" || Array.isArray(result)) {
    throw new CodexError("Invalid Codex response", { sendUnconfirmed: true });
  }
  return result;
}

const readStateMethod = "thread/readState/update";
const indexedThreadID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;
const validRevision = value => typeof value === "string" && value.length > 0 && value.length <= 2048;
const controlReady = () => hasCodexProvider() && !client.connecting && Boolean(client.socket && !client.socket.closed);

function threadReadState(state) {
  if (!validRevision(state?.revision)) return null;
  const { revision, firstUnread } = state;
  if (firstUnread === null) return { revision, firstUnread: null };
  if (firstUnread?.type === "threadStart") return { revision, firstUnread: { type: "threadStart" } };
  if (firstUnread?.type === "turn" && typeof firstUnread.turnId === "string" && metadataThreadId.test(firstUnread.turnId)) {
    return { revision, firstUnread: { type: "turn", turnId: firstUnread.turnId } };
  }
  return null;
}

function checkReadStatePeer(revision, visibility) {
  if (revision !== accountRevision || visibility !== archiveRevision) {
    throw Object.assign(new Error("Conversation list changed"), { status: 409 });
  }
  if (hasCodexProvider() && !controlReady()) throw Object.assign(new Error("Codex is disconnected"), { status: 503 });
  if (!supportsThreadMethod(readStateMethod)) throw Object.assign(new Error("Thread read state unavailable"), { status: 501 });
}

// A separate, demand-driven query keeps offline history and the initial
// directory independent of the control socket. Include only indexed IDs in
// the intersection of Cloudex roots and this account's unarchived threads.
async function directoryReadStates(revision, { target, visibility = archiveRevision, refresh = false } = {}) {
  checkReadStatePeer(revision, visibility);
  const roots = refresh || config.historySource === "cli-local" || !latestThreadHierarchy.length
    ? await listAllThreads(false) : latestThreadHierarchy;
  checkReadStatePeer(revision, visibility);
  const ids = roots.filter(thread => (!target || thread.id === target) && indexedThreadID.test(thread.id)
    && (thread.provider || config.providers[0]) === "codex" && !hasProviderConflict(thread.id)
    && thread.canAcceptDirectInput !== false).map(thread => thread.id);
  if (target && !ids.length) throw Object.assign(new Error("A visible Codex conversation is required"), { status: 403 });
  const data = {};
  for (let start = 0; start < ids.length; start += 100) {
    const includedThreadIds = ids.slice(start, start + 100);
    const allowed = new Set(includedThreadIds);
    for await (const page of codexPages(client, "thread/list", {
      includedThreadIds, currentAccountOnly: true, useStateDbOnly: true, archived: false,
      sourceKinds: CODEX_SOURCE_KINDS, limit: includedThreadIds.length,
    })) {
      checkReadStatePeer(revision, visibility);
      // Older peers can ignore both filters. Never walk a global history
      // page by page for one ID, or accept the same row twice.
      const remaining = allowed.size;
      for (const row of page.data) {
        if (!allowed.delete(row?.id) || row.canAcceptDirectInput === false || isInternalThread(row)
          || threadRelationship(row).isSubagent || projectCwdForThread(row) === null) continue;
        const state = threadReadState(page.readStates?.[row.id]);
        if (state) data[row.id] = state;
      }
      if (!allowed.size || remaining === allowed.size || page.readStates == null) break;
    }
  }
  checkReadStatePeer(revision, visibility);
  for (const id of Object.keys(data)) if (hasProviderConflict(id)) delete data[id];
  return data;
}

// A single event can wake several phones. Share only the in-flight read and
// invalidate it on a receipt, archive, account change or disconnect.
function readStateSnapshot() {
  if (pendingReadStates) return pendingReadStates;
  const revision = accountRevision, visibility = archiveRevision;
  const read = directoryReadStates(revision).catch(error => {
    // An archive can be observed both at commit time and later by the file
    // watcher. Restart a GET once, never an edit or a read across accounts.
    if (error.status !== 409 || revision !== accountRevision || visibility === archiveRevision) throw error;
    return directoryReadStates(revision, { refresh: true });
  }).finally(() => {
    if (pendingReadStates === read) pendingReadStates = null;
  });
  pendingReadStates = read;
  return read;
}

async function markThreadReadState(threadId, revision, { expectedRevision, operation }) {
  if (!validRevision(expectedRevision) || !["read", "unread"].includes(operation)) {
    throw Object.assign(new Error("Expected a read or unread operation and the observed revision"), { status: 422 });
  }
  const visibility = archiveRevision;
  const current = (await directoryReadStates(revision, { target: threadId, visibility }))[threadId];
  checkReadStatePeer(revision, visibility);
  const conflict = () => Object.assign(new Error("Read state changed. Review the latest state before trying again."), { status: 409 });
  if (current?.revision !== expectedRevision) throw conflict();
  // Codex compares the exact revision again at dispatch. A concurrent
  // completion is a conflict even when the unread marker did not move.
  let result;
  try {
    result = await requestThreadMethod(readStateMethod, { threadId, expectedRevision, operation: { type: operation } }, revision);
  } catch (error) {
    if (error.error?.data?.reason === "readStateConflict" || revision !== accountRevision) throw conflict();
    throw error;
  }
  checkReadStatePeer(revision, visibility);
  pendingReadStates = null;
  const readState = threadReadState(result?.readState);
  if (!readState || (operation === "read" ? readState.firstUnread !== null : readState.firstUnread?.type !== "threadStart")) {
    throw new CodexError("Invalid Codex read state response");
  }
  return { threadId, readState };
}

async function readThreadGoal(threadId, revision) {
  if (!supportsThreadMethod("thread/goal/get") || await providerForThread(threadId) !== "codex") {
    throw Object.assign(new Error("Thread goals are unavailable"), { status: 501 });
  }
  await indexedMainThread(threadId, revision);
  const result = await requestThreadMethod("thread/goal/get", { threadId }, revision);
  if (revision !== accountRevision) throw Object.assign(new Error("Thread identity changed"), { status: 409 });
  if (result?.goal === null) return null;
  const goal = threadGoal(threadId, result?.goal);
  if (!goal) throw new CodexError("Invalid Codex goal");
  return goal;
}

function assertCanArchive(threads, queue, revision) {
  if (revision !== accountRevision) throw Object.assign(new Error("Thread identity changed"), { status: 409 });
  assertUniqueProvider(threads[0].id);
  const ids = new Set(threads.map(thread => thread.id));
  if (threads.some(thread => thread.status?.type === "active" || ["active", "waiting", "pending"].includes(thread.agentStatus)
      || ownedRunningThreads.has(thread.id) || client.getActiveTurn(thread.id))
    || [...pendingApprovals.values()].some(({ approval }) => ids.has(approval.threadId))
    || [...pendingInputs.values()].some(({ input }) => ids.has(input.threadId))
    || queue.items.some(item => ["running", "dispatching", "unconfirmed"].includes(item.status))) {
    throw Object.assign(new Error("A task, request or message is still in progress"), { status: 409 });
  }
}

function turnOptions(data) {
  const { clientUserMessageId, serviceTierForTurn } = data;
  for (const value of [clientUserMessageId, serviceTierForTurn]) {
    if (value != null && (typeof value !== "string" || !value.trim() || value.length > 200)) {
      throw Object.assign(new Error("Invalid client message ID or service tier"), { status: 422 });
    }
  }
  return {
    clientUserMessageId: clientUserMessageId || null,
    ...(serviceTierForTurn ? { serviceTierForTurn } : {}),
    model: data.model || null,
    effort: data.effort || null,
    approvalPolicy: data.approvalPolicy || "on-request",
    approvalsReviewer: data.approvalsReviewer || "user",
    sandboxPolicy: sandboxPolicyFor(data.sandbox || "workspace-write"),
  };
}

function validateExpectedTurnId(id) {
  if (id != null && (typeof id !== "string" || !id.trim() || id.length > 200)) {
    throw Object.assign(new Error("Invalid expected turn ID"), { status: 422 });
  }
}

async function createCodexThread(method, params, clientId, scope) {
  const result = await submitWrite(params.threadId ?? null, clientId, () => scopedWrite(method, params, scope));
  const thread = result?.thread || result;
  if (typeof thread?.id !== "string" || !thread.id.trim() || thread.id === params.threadId) {
    throw new CodexError("Missing or invalid new thread ID in Codex response", { sendUnconfirmed: true });
  }
  assertWritableThread(thread);
  // Both operations automatically subscribe this controller to the new thread.
  rememberProvider(thread.id, "codex");
  client.markThreadSubscribed(thread.id);
  if (hasProviderConflict(thread.id)) {
    scheduleThreadUnsubscribe(thread.id);
    assertUniqueProvider(thread.id, true);
  }
  return thread;
}

async function startCodexTurn(threadId, input, settings, scope, resume = false) {
  checkDirectoryScope(scope);
  if (ownedRunningThreads.has(threadId)) {
    throw Object.assign(new Error("此会话已有正在执行的 Cloudex 任务，请等待完成或使用引导对话。"), { status: 409 });
  }
  const owned = { submitted: false, turnId: null };
  ownedRunningThreads.set(threadId, owned);
  try {
    const checkResume = thread => {
      checkDirectoryScope(scope);
      assertUniqueProvider(threadId);
      if (owned.archived || archivingThreads.has(threadId)) throw Object.assign(new Error("会话已归档或正在归档"), { status: 409 });
      if (thread !== undefined) assertWritableThread(thread, threadId);
    };
    const resumed = resume ? await client.subscribeThread(threadId, checkResume) : null;
    checkResume(resumed?.thread);
    if (resumed?.thread?.status?.type === "active" || client.getActiveTurn(threadId)) {
      throw Object.assign(new Error("此会话正在运行，请使用引导或排队发送"), { status: 409 });
    }
    const result = await submitWrite(threadId, settings.clientUserMessageId, () => {
      owned.submitted = true;
      return scopedWrite("turn/start", { threadId, input, ...settings }, scope);
    });
    const turn = result?.turn || result;
    if (typeof turn?.id !== "string" || !turn.id.trim()) throw new CodexError("Missing turn ID in Codex response");
    if (ownedRunningThreads.get(threadId) === owned) {
      owned.turnId = turn.id;
      const status = owned.earlyTerminal?.get(turn.id);
      if (status) turn.status = status;
      if (["completed", "failed", "interrupted", "cancelled", "canceled"].includes(turn.status)) ownedRunningThreads.delete(threadId);
    }
    return { thread: resumed?.thread || resumed || null, turn };
  } catch (error) {
    error.sendUnconfirmed ??= owned.submitted && writeResultUnconfirmed(error);
    if (ownedRunningThreads.get(threadId) === owned) {
      if (owned.submitted && error.sendUnconfirmed) owned.unconfirmed = true;
      else ownedRunningThreads.delete(threadId);
    }
    throw error;
  } finally {
    scheduleThreadUnsubscribe(threadId, 2000);
  }
}

function isUnfinishedTurn(turn) {
  if (typeof turn?.id !== "string" || !turn.id.trim()) return false;
  const status = String(turn.status || "").toLowerCase();
  return ["inprogress", "in_progress", "active"].includes(status) || (!status && !turn.completedAt);
}

async function resolveActiveTurn(threadId, expectedTurnId) {
  validateExpectedTurnId(expectedTurnId);
  const observed = client.getActiveTurn(threadId);
  let thread = await writableThread(threadId, { live: true });
  let latest;
  let source = "thread/read";
  if (!thread || usesWindowsCliFallback()) {
    const detail = await readThreadDetail(threadId, { limit: 1, messagesOnly: true });
    thread = detail.thread;
    latest = detail.turns.at(-1);
    source = "cli-local";
  } else if (!thread.status?.type || thread.status.type === "active") {
    if (thread.historyMode === "paginated") {
      // Turn controls need only the latest header, never the entire item stream.
      try {
        const page = await client.request("thread/turns/list", { threadId, limit: 1, sortDirection: "desc", itemsView: "notLoaded" });
        latest = page.data[0];
        source = "thread/turns/list";
      } catch (error) {
        if (error.error?.code !== -32601) throw error;
      }
    }
    if (source === "thread/read") {
      const result = thread.turns?.length ? thread : await client.request("thread/read", { threadId, includeTurns: true });
      thread = result.thread || result;
      assertWritableThread(thread);
      latest = thread.turns?.at(-1);
    }
  }
  const current = client.getActiveTurn(threadId);
  if ((thread.status?.type && thread.status.type !== "active") || !isUnfinishedTurn(latest)) {
    throw Object.assign(new Error("No active turn for this thread"), { status: 409 });
  }
  if ((expectedTurnId && expectedTurnId !== latest.id) || (current && current !== latest.id) || (observed && observed !== current)) {
    throw Object.assign(new Error("任务已经切换，请确认当前回合后再试"), { status: 409 });
  }
  const { turns, ...summary } = thread;
  return { turnId: latest.id, source, thread: summary };
}

function isStaleTurnError(error) {
  // A stale expectedTurnId can race with turn completion or a reconnect.
  // JSON-RPC method-not-found is a different failure and must remain visible.
  if (!error?.error || error.error.code === -32601) return false;
  const message = String(error?.message || "").toLowerCase();
  return message.includes("not found")
    || message.includes("no active turn")
    || message.includes("expected turn");
}

async function localTurnOptions(data, message) {
  const input = await inputFrom({ message, files: data.files }, { preserveWhitespace: true });
  if (input.some(part => part.type === "image")) throw Object.assign(new Error("This CLI only supports local image files"), { status: 422 });
  return {
    prompt: input.find(part => part.type === "text")?.text || "",
    files: input.filter(part => part.type === "localImage"),
    model: data.model || null,
    effort: data.effort || null,
  };
}

async function submitCliTurn(provider, threadId, data, scope, cwd) {
  const { clientUserMessageId } = turnOptions(data);
  const options = {
    ...await localTurnOptions(data, threadId ? data.message : data.prompt),
    permissionMode: data.claudePermissionMode || "manual",
    onEvent: publish,
  };
  checkDirectoryScope(scope);
  const result = await submitWrite(threadId, clientUserMessageId, () => threadId
    ? cliProviders[provider].sendMessage(threadId, options)
    : cliProviders[provider].startThread({ ...options, cwd: cwd || config.defaultCwd }));
  checkDirectoryScope(scope, true);
  return result;
}

async function windowsTurnOptions(data, message) {
  return {
    ...await localTurnOptions(data, message),
    sandbox: data.sandbox || "workspace-write",
    approvalPolicy: data.approvalPolicy || "on-request",
    approvalsReviewer: data.approvalsReviewer || "user",
    onAppMessage: publish,
  };
}

async function sendThreadMessage(threadId, data, scope, queued = false) {
  checkDirectoryScope(scope);
  // Reject a repeated submission before resuming the writer, even if the
  // preceding turn is still active and its HTTP response has been lost.
  if (typeof data.clientUserMessageId === "string") checkWriteKey(threadId, data.clientUserMessageId);
  const provider = await providerForThread(threadId);
  if (data.collaborationMode && (provider !== "codex" || usesWindowsCliFallback())) {
    throw Object.assign(new Error("This provider does not support Codex collaboration modes"), { status: 422 });
  }
  if (queued) await verifyQueueDestination(threadId, scope);
  if (provider !== "codex") return submitCliTurn(provider, threadId, data, scope);
  if (usesWindowsCliFallback()) {
    if (ownedRunningThreads.has(threadId)) throw Object.assign(new Error("此会话正在运行，请排队发送"), { status: 409 });
    // A second resume must not race the first process before its rollout exists.
    ownedRunningThreads.set(threadId, { submitted: false });
    try {
      const source = await writableThread(threadId);
      if (source?.status?.type === "active") throw Object.assign(new Error("此会话正在运行，请排队发送"), { status: 409 });
      const options = await windowsTurnOptions(data, data.message);
      const resumed = await submitWrite(threadId, turnOptions(data).clientUserMessageId, () => resumeWindowsThread({ threadId, ...options }));
      return { thread: null, turn: { id: resumed.turnId, status: "inProgress" } };
    } finally {
      ownedRunningThreads.delete(threadId);
    }
  }
  const input = await inputFrom(data, { preserveWhitespace: true });
  const settings = { ...turnOptions(data), ...await collaborationFor(data) };
  const source = await writableThread(threadId, { live: true });
  if (source?.status?.type === "active") throw Object.assign(new Error("此会话正在运行，请使用引导或排队发送"), { status: 409 });
  if (queued && (await messageQueue.list(threadId)).paused) throw Object.assign(new Error("队列已暂停"), { status: 409 });
  return startCodexTurn(threadId, input, settings, scope, true);
}

export async function handle(req, res, url) {
  if (req.method === "OPTIONS") {
    res.writeHead(204, {
      "access-control-allow-origin": "*",
      "access-control-allow-headers": "authorization, content-type, x-cloudex-directory-scope",
      "access-control-allow-methods": "GET, POST, OPTIONS",
    });
    return res.end();
  }
  if (!authOk(req, url)) return json(res, 401, { error: "Unauthorized" });
  const requestScope = directoryScope();
  const expectedScope = req.headers["x-cloudex-directory-scope"];
  if (expectedScope !== undefined) checkDirectoryScope(expectedScope);

  if (req.method === "GET" && url.pathname === "/api/health") {
    return json(res, 200, {
      ok: true,
      controller: "cloudex-codex-control",
      codexConnected: controlReady(),
      threadReadState: controlReady() && supportsThreadMethod(readStateMethod),
      qwenAvailable: config.providers.includes("qwen"),
      claudeAvailable: config.providers.includes("claude"),
      agentProvider: config.agentProvider,
      controlSocket: config.controlSocketPath,
      mode: config.providers.length > 1 ? "multi-provider"
        : !hasCodexProvider() ? config.agentProvider + "-cli"
        : config.historySource === "cli-local" ? "cli-local-history" : "api-only",
      historySource: config.historySource,
      compressedHistory: supportsCompressedHistory,
      streamLeaseIds: true,
      codexSessionsDir: config.codexSessionsDir,
      host: config.host,
      port: config.port,
      fileRoots: config.fileRoots,
      messageQueue: true,
      threadRename: supportsThreadMethod("thread/name/set"),
      threadGoal: supportsThreadMethod("thread/goal/get"),
      threadUnarchive: hasCodexProvider() && (config.historySource === "cli-local" || supportsThreadMethod("thread/unarchive")),
      cliThreadUnarchive: config.providers.some(name => Object.hasOwn(cliProviders, name)),
      ownedRunningThreadCount: ownedRunningThreads.size,
      pendingApprovalCount: visibleRequests(pendingApprovals, "approval").length,
      pendingInputCount: visibleRequests(pendingInputs, "input").length,
    });
  }
  if (req.method === "GET" && url.pathname === "/api/models") {
    return json(res, 200, await listModels());
  }
  const queueMatch = url.pathname.match(/^\/api\/threads\/([^/]+)\/queue$/);
  if (queueMatch) {
    const threadId = decodeURIComponent(queueMatch[1]);
    const queue = await messageQueue.list(threadId);
    // A detached rollout can still answer thread/read. Before disclosing
    // an old journal or letting it resume, verify current list membership.
    if (messageQueue.requiresReview(threadId)) await verifyQueueDestination(threadId, requestScope);
    else if (req.method === "GET" && queue.items.length && config.providers.length > 1) await providerForThread(threadId);
    checkDirectoryScope(requestScope);
    assertUniqueProvider(threadId);
    if (req.method === "GET") return json(res, 200, queue);
    if (req.method === "POST") {
      const data = await body(req);
      checkDirectoryScope(requestScope);
      if (data.expectedTurnId != null) await resolveActiveTurn(threadId, data.expectedTurnId);
      else await writableThread(threadId);
      if (data.action === "resume") await verifyQueueDestination(threadId, requestScope);
      if (data.action) return json(res, 200, await messageQueue.update(threadId, data, requestScope));
      if (usesWindowsCliFallback() || await providerForThread(threadId) !== "codex") await localTurnOptions(data, data.message);
      else await inputFrom(data);
      turnOptions(data);
      if (data.collaborationMode) await collaborationFor(data);
      return json(res, 202, await messageQueue.add(threadId, data, requestScope));
    }
  }
  if (req.method === "GET" && url.pathname === "/api/collaboration-modes") {
    if (!hasCodexProvider() || usesWindowsCliFallback()) return json(res, 200, { data: [], supported: false });
    const result = await client.request("collaborationMode/list", {});
    return json(res, 200, { ...result, supported: true });
  }
  if (req.method === "GET" && url.pathname === "/api/projects") {
    const scope = directoryScope();
    const threads = await listAllThreads(false);
    if (scope !== directoryScope()) throw Object.assign(new Error("Directory changed"), { status: 409 });
    const projects = projectsFromThreads(threads);
    return json(res, 200, { data: projects, total: visibleThreadCount(projects), directoryScope: scope });
  }
  if (req.method === "GET" && url.pathname === "/api/read-states") {
    return json(res, 200, { data: await readStateSnapshot() }, { accountBound: true });
  }
  if (req.method === "GET" && url.pathname === "/api/search/messages") {
    const query = url.searchParams.get("q") || "";
    try {
      const data = await searchConversationMessages(query, res);
      if (!res.destroyed && !res.writableEnded) return json(res, 200, { data });
    } catch (error) {
      if (!res.destroyed && !res.writableEnded) throw error;
    }
    return;
  }
  if (req.method === "GET" && url.pathname === "/api/threads") {
    const archived = url.searchParams.has("archived") ? url.searchParams.get("archived") === "true" : false;
    const data = await listAllThreads(archived);
    return json(res, 200, { data, nextCursor: null, total: data.length });
  }
  if (req.method === "GET" && url.pathname === "/api/events") {
    res.cloudexMobile = url.searchParams.get("view") === "mobile";
    res.writeHead(200, {
      "content-type": "text/event-stream; charset=utf-8",
      "cache-control": "no-cache, no-transform",
      "x-accel-buffering": "no",
      connection: "keep-alive",
      "access-control-allow-origin": "*",
    });
    const cleanup = subscribeGlobal(res);
    writeSse(res, "ready", { mode: "api-only", directoryScope: directoryScope() });
    if (latestProjectSnapshot) writeSse(res, "threads/changed", { reason: "replay", ...latestProjectSnapshot });
    for (const approval of visibleRequests(pendingApprovals, "approval")) writeSse(res, "approval/requested", approval);
    for (const input of visibleRequests(pendingInputs, "input")) writeSse(res, "input/requested", input);
    scheduleThreadSync("client-connected", 0);
    const keepAlive = setInterval(() => res.write(": keep-alive\n\n"), 15000);
    res.on("close", () => { clearInterval(keepAlive); cleanup(); });
    return;
  }
  if (req.method === "GET" && url.pathname === "/api/files") {
    return json(res, 200, await fileListing(url.searchParams.get("path")));
  }
  if (req.method === "POST" && url.pathname === "/api/uploads/image") {
    const image = await imageBody(req);
    checkDirectoryScope(requestScope);
    const file = await saveUploadedImage(image, req.headers["content-type"]?.split(";")[0]);
    return json(res, 201, file);
  }
  if (req.method === "GET" && url.pathname === "/api/review") {
    return json(res, 200, await projectReview(url.searchParams.get("path")));
  }
  if (req.method === "GET" && url.pathname === "/api/file") {
    return sendFilePreview(res, url.searchParams.get("path"), url.searchParams.get("previewRoot"));
  }
  if (req.method === "GET" && url.pathname === "/api/approvals") {
    return json(res, 200, { data: visibleRequests(pendingApprovals, "approval") });
  }
  if (req.method === "GET" && url.pathname === "/api/inputs") {
    return json(res, 200, { data: visibleRequests(pendingInputs, "input") });
  }
  const inputMatch = url.pathname.match(/^\/api\/inputs\/([^/]+)\/respond$/);
  if (req.method === "POST" && inputMatch) {
    const id = decodeURIComponent(inputMatch[1]);
    const pending = pendingInputs.get(id);
    if (!pending) return json(res, 409, { error: "Input request is no longer pending" });
    const { input, rpcId } = pending;
    const response = await body(req);
    assertUniqueProvider(input.threadId);
    if (pendingInputs.get(id) !== pending || response.requestKey !== input.requestKey) {
      return json(res, 409, { error: "Input request has changed" });
    }
    if (["item/tool/requestUserInput", "tool/requestUserInput"].includes(input.method)) {
      if (!response.answers || typeof response.answers !== "object" || Array.isArray(response.answers)) {
        return json(res, 422, { error: "answers must be an object" });
      }
      for (const question of input.questions || []) {
        if (!Array.isArray(response.answers[question.id]?.answers)
          || !response.answers[question.id].answers.every((answer) => typeof answer === "string")) {
          return json(res, 422, { error: `Missing answer for ${question.id}` });
        }
      }
      client.respondServerRequest(rpcId, { answers: response.answers });
    } else {
      if (!["accept", "decline", "cancel"].includes(response.action)) {
        return json(res, 422, { error: "Invalid elicitation action" });
      }
      if (response.action === "accept" && response.content !== undefined
        && (!response.content || typeof response.content !== "object" || Array.isArray(response.content))) {
        return json(res, 422, { error: "content must be an object" });
      }
      client.respondServerRequest(rpcId, response.action === "accept"
        ? { action: "accept", content: response.content || {} }
        : { action: response.action });
    }
    resolveServerRequest(id);
    return json(res, 200, { ok: true });
  }
  const approvalMatch = url.pathname.match(/^\/api\/approvals\/([^/]+)\/respond$/);
  if (req.method === "POST" && approvalMatch) {
    const id = decodeURIComponent(approvalMatch[1]);
    const pendingApproval = pendingApprovals.get(id);
    if (!pendingApproval) {
      const error = new Error("Approval request is no longer pending");
      error.status = 409;
      throw error;
    }
    const data = await body(req);
    const decision = String(data.decision || "");
    assertUniqueProvider(pendingApproval.approval.threadId);
    if (pendingApprovals.get(id) !== pendingApproval || data.requestKey !== pendingApproval.approval.requestKey) {
      return json(res, 409, { error: "Approval request has changed" });
    }
    if (!pendingApproval.approval.availableDecisions.includes(decision)) {
      const error = new Error("This decision is unavailable for the current approval request");
      error.status = 422;
      throw error;
    }
    if (pendingApproval.approval.method === "item/permissions/requestApproval") {
      const permissions = ["accept", "acceptForSession"].includes(decision) ? (pendingApproval.requestParams.permissions || {}) : {};
      const scope = decision === "acceptForSession" ? "session" : "turn";
      client.respondServerRequest(pendingApproval.rpcId, { permissions, scope });
    } else {
      client.respondServerRequest(pendingApproval.rpcId, { decision });
    }
    await resolveServerRequest(id, { decision });
    scheduleThreadSync("approval-resolved", 100);
    return json(res, 200, { ok: true, id, decision });
  }
  const detailMatch = url.pathname.match(/^\/api\/threads\/([^/]+)$/);
  if (req.method === "GET" && detailMatch) {
    const threadId = decodeURIComponent(detailMatch[1]);
    const rawLimit = url.searchParams.get("limit");
    const requestedLimit = rawLimit === null ? 12 : Number.parseInt(rawLimit, 10);
    const limit = Number.isFinite(requestedLimit) ? Math.min(20, Math.max(1, requestedLimit)) : 12;
    const before = url.searchParams.get("before") || null;
    const around = url.searchParams.get("around") || null;
    const compact = url.searchParams.get("view") === "compact";
    const includeChanges = url.searchParams.get("includeChanges") === "1";
    const result = await readThreadDetail(threadId, { limit, before, around, compact, includeChanges });
    const page = compact ? compactThreadDetail(result, includeChanges) : result;
    const sync = compact && !before && !around && url.searchParams.get("sync") === "1";
    return json(res, 200, sync ? mobileHistoryPage(page, url.searchParams.get("base")) : page);
  }
  const turnDetailMatch = url.pathname.match(/^\/api\/threads\/([^/]+)\/turns\/([^/]+)$/);
  if (req.method === "GET" && turnDetailMatch) {
    const threadId = decodeURIComponent(turnDetailMatch[1]);
    const turnId = decodeURIComponent(turnDetailMatch[2]);
    const detail = await readThreadDetail(threadId, { limit: 1, around: turnId });
    const turn = detail.turns.find((candidate) => candidate.id === turnId);
    if (!turn) {
      const error = new Error("Turn not found");
      error.status = 404;
      throw error;
    }
    return json(res, 200, { turn: { ...turn, detailsLoaded: true, processItemCount: null } });
  }
  const messageIndexMatch = url.pathname.match(/^\/api\/threads\/([^/]+)\/message-index$/);
  if (req.method === "GET" && messageIndexMatch) {
    const threadId = decodeURIComponent(messageIndexMatch[1]);
    const query = url.searchParams.get("q");
    const term = normalizedSearchTerm(query);
    const options = messageSearchOptions(term, res);
    try {
      const detail = await readThreadDetail(threadId, options);
      options.checkCurrent();
      const data = searchableConversationMessages(detail.turns, term);
      return json(res, 200, query == null ? { data } : { data, query });
    } catch (error) {
      if (!res.destroyed && !res.writableEnded) throw error;
    }
    return;
  }
  const streamMatch = url.pathname.match(/^\/api\/threads\/([^/]+)\/stream$/);
  const leaseMatch = url.pathname.match(/^\/api\/threads\/([^/]+)\/lease$/);
  if (req.method === "POST" && leaseMatch) {
    renewThreadLease(decodeURIComponent(leaseMatch[1]), undefined, streamLeaseId(url));
    return json(res, 200, {});
  }
  if (req.method === "GET" && streamMatch) {
    const leaseId = streamLeaseId(url);
    const leased = url.searchParams.get("lease") === "1";
    if (leaseId && !leased) return json(res, 422, { error: "leaseId requires lease=1" });
    res.cloudexMobile = url.searchParams.get("view") === "mobile";
    const threadId = decodeURIComponent(streamMatch[1]);
    const provider = await providerForThread(threadId);
    checkDirectoryScope(requestScope);
    let uncertainSource = false;
    if (provider === "codex" && config.historySource !== "cli-local") {
      const account = historyAccount;
      if (!latestThreadHierarchy.length && eventHistory.has(threadId) && removedItems.size) await listAllThreads(false);
      const parent = remoteForkParents.get(threadId);
      if (parent) uncertainSource = !await completeRemoteLineage(parent) && removedItems.size > 0;
      checkHistoryAccount(account);
      registerFork(threadId, forkLineage(parent));
    }
    if (provider === "codex" && config.historySource === "cli-local" && !forkSources.has(threadId)
        && (eventHistory.has(threadId) || removedItems.size)) {
      const account = historyAccount;
      const sources = await cliForkSources(threadId).catch(() => null);
      checkHistoryAccount(account);
      if (sources) registerFork(threadId, sources);
      else uncertainSource = removedItems.size > 0 && eventHistory.has(threadId);
    }
    if (res.destroyed || res.writableEnded) return;
    checkDirectoryScope(requestScope);
    assertUniqueProvider(threadId);
    res.writeHead(200, {
      "content-type": "text/event-stream; charset=utf-8",
      "cache-control": "no-cache, no-transform",
      "x-accel-buffering": "no",
      connection: "keep-alive",
      "access-control-allow-origin": "*",
    });
    subscribe(threadId, res, leased, leaseId);
    writeSse(res, "ready", { threadId, mode: "api-only" });
    replayEvents(threadId, res, req.headers["last-event-id"], uncertainSource);
    if (provider !== "codex") {
      writeSse(res, "subscribed", { threadId, provider });
    } else if (usesWindowsCliFallback()) {
      // Windows runs the Codex CLI as a child process. Its JSONL events are
      // bridged into publish() below, so the SSE channel stays open and the
      // app receives live notifications instead of polling only.
      writeSse(res, "subscribed", { threadId });
    } else {
      // Viewing history must not claim the Codex writer; sending a turn resumes the thread.
      writeSse(res, "read-only", { threadId });
    }
    return;
  }

  if (req.method === "POST" && url.pathname === "/api/threads") {
    const data = await body(req);
    if (typeof data.clientUserMessageId === "string") checkWriteKey(null, data.clientUserMessageId);
    const provider = data.provider ?? config.providers[0];
    if (!config.providers.includes(provider)) {
      throw Object.assign(new Error("Requested provider is not enabled"), { status: 422 });
    }
    if (data.collaborationMode && (provider !== "codex" || usesWindowsCliFallback())) {
      throw Object.assign(new Error("This provider does not support Codex collaboration modes"), { status: 422 });
    }
    const collaboration = data.collaborationMode ? await collaborationFor(data) : {};
    const noProject = data.noProject === true || data.cwd === NO_PROJECT_CWD;
    const cwd = noProject ? null : (await normalizeWorkspacePath(data.cwd, { threadCwd: true })).path;
    let thread = null;
    let turn = null;
    if (provider !== "codex") {
      ({ thread, turn } = await submitCliTurn(provider, null, data, requestScope, cwd));
    } else if (usesWindowsCliFallback()) {
      const options = await windowsTurnOptions(data, data.prompt);
      const threadId = await submitWrite(null, turnOptions(data).clientUserMessageId,
        () => startWindowsThread({ cwd: cwd || config.defaultCwd, ...options }));
      try { thread = (await readCliThreadById(threadId)).thread; }
      catch (error) { error.sendUnconfirmed = true; throw error; }
    } else {
      const input = data.prompt != null || data.files != null
        ? await inputFrom({ message: data.prompt, files: data.files }, { preserveWhitespace: true }) : null;
      const settings = { ...turnOptions(data), ...collaboration };
      const params = {
        historyMode: "paginated",
        model: data.model || null,
        sandbox: data.sandbox || "workspace-write",
        approvalPolicy: data.approvalPolicy || "on-request",
        approvalsReviewer: data.approvalsReviewer || "user",
        personality: data.personality || null,
      };
      if (cwd) params.cwd = cwd;
      thread = await createCodexThread("thread/start", params, settings.clientUserMessageId, requestScope);
      if (input) {
        try { ({ turn } = await startCodexTurn(thread.id, input, settings, requestScope)); }
        catch (error) {
          checkDirectoryScope(requestScope, true);
          scheduleThreadSync("thread-created", 100);
          assertUniqueProvider(thread.id, true);
          if (!data.clientUserMessageId) throw error;
          return json(res, 201, { thread, turn: null, sendError: error.message, sendUnconfirmed: error.sendUnconfirmed === true });
        }
      } else scheduleThreadUnsubscribe(thread.id, 2000);
    }
    rememberProvider(thread.id, provider);
    assertUniqueProvider(thread.id, true);
    scheduleThreadSync("thread-created", 100);
    return json(res, 201, { thread, turn });
  }

  const threadMatch = url.pathname.match(/^\/api\/threads\/([^/]+)(?:\/(message|steer|stop|archive|unarchive|rename|fork|goal|read-state))?$/);
  if (threadMatch) {
    const threadId = decodeURIComponent(threadMatch[1]);
    const action = threadMatch[2];
    const revision = accountRevision;
    if (["rename", "archive", "unarchive", "goal", "read-state"].includes(action) && !metadataThreadId.test(threadId)) {
      throw Object.assign(new Error("Invalid thread ID"), { status: 422 });
    }
    if (req.method === "GET" && action === "goal") {
      return json(res, 200, { goal: await readThreadGoal(threadId, revision) });
    }
    if (req.method === "POST" && action === "read-state") {
      return json(res, 200, await markThreadReadState(threadId, revision, await body(req)));
    }
    if (req.method === "POST" && action === "rename") {
      const data = await body(req);
      const name = typeof data.name === "string" ? data.name.trim() : "";
      if (name.length > 400 || [...name].length > 200 || !/[^\s\p{Default_Ignorable_Code_Point}]/u.test(name)
        || /[\p{Cc}\p{Cs}\p{Zl}\p{Zp}\u202a-\u202e\u2066-\u2069]/u.test(name)) {
        throw Object.assign(new Error("A single-line thread name of 1–200 characters is required"), { status: 422 });
      }
      if (await providerForThread(threadId) !== "codex") throw Object.assign(new Error("Only Codex supports renaming"), { status: 501 });
      await writeThreadMetadata("thread/name/set", threadId, revision, { name });
      invalidateThreadList();
      scheduleThreadSync("thread-renamed");
      return json(res, 200, { threadId, name });
    }
    if (req.method === "POST" && action === "unarchive") {
      const { archiveScope, provider: expected } = await body(req);
      if (!["cloudex", "codex"].includes(archiveScope)) throw Object.assign(new Error("Invalid archiveScope"), { status: 422 });
      const provider = await archiveProvider(threadId, expected);
      if (provider !== "codex" || config.historySource === "cli-local") {
        const archived = (await listAllThreads(true, { fresh: true })).find(thread => thread.id === threadId);
        if (revision !== accountRevision || archived?.archiveScope !== archiveScope
            || (archived.provider || config.providers[0]) !== provider) {
          throw Object.assign(new Error("Archive changed. Refresh and try again."), { status: 409 });
        }
        assertWritableThread(archived);
      } else if (archiveScope !== "codex") {
        throw Object.assign(new Error("Archive scope changed"), { status: 409 });
      }
      if (provider !== "codex") {
        await restoreLocalArchive(cliProviders[provider], provider, threadId);
      } else if (archiveScope === "codex") {
        const result = await writeThreadMetadata("thread/unarchive", threadId, revision);
        if (result?.thread?.id !== threadId) throw new CodexError("Invalid restored thread ID", { sendUnconfirmed: true });
      }
      // A native archive can also have an older Cloudex-only marker.
      if (provider === "codex" && config.historySource === "cli-local") await archiveCliThread(threadId, false);
      invalidateThreadList();
      scheduleThreadSync("thread-unarchived");
      return json(res, 200, { threadId, archived: false });
    }
    if (req.method === "POST" && action === "message") {
      const data = await body(req);
      const queue = await messageQueue.list(threadId);
      if (queue.items.some(item => ["pending", "running", "dispatching", "blocked", "unconfirmed"].includes(item.status))) {
        throw Object.assign(new Error("此会话已有排队消息，请加入队列或先处理现有队列"), { status: 409 });
      }
      let result;
      try { result = await sendThreadMessage(threadId, data, requestScope); }
      catch (error) { error.sendUnconfirmed ??= false; throw error; }
      const { thread, turn } = result;
      scheduleThreadSync("message-sent", 100);
      return json(res, 202, { thread, turn });
    }
    if (req.method === "POST" && action === "steer") {
      const provider = await providerForThread(threadId);
      if (provider !== "codex") {
        throw Object.assign(new Error(`${provider} provider does not support turn steering`), { status: 501 });
      }
      if (usesWindowsCliFallback()) {
        const error = new Error("Codex turn steering is not supported by the Windows CLI fallback");
        error.status = 501;
        throw error;
      }
      const data = await body(req);
      const input = await inputFrom(data, { preserveWhitespace: true });
      const { clientUserMessageId } = turnOptions(data);
      const resolved = await resolveActiveTurn(threadId, data.expectedTurnId);
      let result;
      try {
        result = await submitWrite(threadId, clientUserMessageId, () => scopedWrite("turn/steer", {
          threadId,
          input,
          clientUserMessageId,
          expectedTurnId: resolved.turnId,
        }, requestScope));
      } catch (error) {
        if (isStaleTurnError(error)) {
          if (client.getActiveTurn(threadId) === resolved.turnId) client.clearActiveTurn(threadId);
          throw Object.assign(new Error("回合已结束或发生变化，引导内容已保留"), { status: 409, sendUnconfirmed: false });
        }
        throw error;
      }
      if (result?.turnId != null && result.turnId !== resolved.turnId) {
        throw new CodexError("Unexpected turn ID in Codex steering response", { sendUnconfirmed: true });
      }
      scheduleThreadSync("turn-steered", 100);
      return json(res, 202, {
        thread: resolved.thread,
        turn: result,
        turnId: resolved.turnId,
        source: resolved.source,
      });
    }
    if (req.method === "POST" && action === "fork") {
      const provider = await providerForThread(threadId);
      if (provider !== "codex") {
        throw Object.assign(new Error(`${provider} provider does not support thread forking`), { status: 501 });
      }
      if (usesWindowsCliFallback()) {
        const error = new Error("Fork is not supported on Windows CLI mode");
        error.status = 501;
        throw error;
      }
      const data = await body(req);
      const turnId = typeof data.turnId === "string" ? data.turnId.trim() : "";
      if (!turnId) {
        const error = new Error("turnId is required");
        error.status = 422;
        throw error;
      }
      const position = data.position ?? "through";
      if (!["before", "through", "after"].includes(position)) {
        throw Object.assign(new Error("position must be before or through"), { status: 422 });
      }
      const hasEditedMessage = Object.hasOwn(data, "message");
      const input = hasEditedMessage ? await inputFrom(data, { preserveWhitespace: true }) : null;
      if (!hasEditedMessage && data.files != null && (!Array.isArray(data.files) || data.files.length)) {
        throw Object.assign(new Error("message is required with attachments"), { status: 422 });
      }
      const source = await writableThread(threadId);
      if (hasEditedMessage && position === "before" && (source.historyMode === "paginated" || data.sourceItemId != null)) {
        const options = { around: turnId, limit: 1, messagesOnly: true };
        const items = source._statusFromHistory
          ? (await readCliThreadById(threadId, options)).turns.find(t => t.id === turnId)?.items
          : source.historyMode === "paginated"
          ? await loadNativeItems(client, threadId, turnId)
          : (await readNativeThread(client, threadId, options)).turns.find(t => t.id === turnId)?.items;
        const users = items?.filter(item => item.type === "userMessage") || [];
        if (users.length !== 1 || (data.sourceItemId != null && data.sourceItemId !== users[0].id)) {
          throw Object.assign(new Error("原消息已变化或该轮含有追加消息，请刷新后确认"), { status: 409 });
        }
      }
      const forkParams = { threadId, excludeTurns: true, ...(input ? { deferGoalContinuation: true } : {}) };
      const settings = { ...turnOptions(data), ...await collaborationFor(data) };
      if (position === "before") forkParams.beforeTurnId = turnId;
      else forkParams.lastTurnId = turnId;
      const forkedThread = await createCodexThread("thread/fork", forkParams, settings.clientUserMessageId, requestScope);
      registerFork(forkedThread.id, forkLineage(threadId));

      let turn = null;
      let sendError;
      let sendUnconfirmed;
      if (input) {
        try { ({ turn } = await startCodexTurn(forkedThread.id, input, settings, requestScope)); }
        catch (error) {
          checkDirectoryScope(requestScope, true);
          sendError = error.message || "Failed to send edited message";
          sendUnconfirmed = error.sendUnconfirmed === true;
        }
      } else scheduleThreadUnsubscribe(forkedThread.id, 2000);
      assertUniqueProvider(forkedThread.id, true);
      scheduleThreadSync("thread-forked", 100);
      return json(res, 201, { thread: forkedThread, turn, ...(sendError ? { sendError, sendUnconfirmed } : {}) });
    }
    if (req.method === "POST" && action === "stop") {
      const data = await body(req);
      const provider = await providerForThread(threadId);
      const windows = usesWindowsCliFallback();
      const resolved = data.expectedTurnId != null || (provider === "codex" && !windows)
        ? await resolveActiveTurn(threadId, data.expectedTurnId)
        : await writableThread(threadId);
      await messageQueue.update(threadId, { action: "pause" }, requestScope);
      if (provider === "qwen") {
        const stopped = await qwenProvider.stopThread(threadId);
        if (!stopped) {
          const error = new Error("No active Qwen Code turn for this thread");
          error.status = 409;
          throw error;
        }
        scheduleThreadSync("turn-stopped", 100);
        return json(res, 200, { stopped: true, threadId, turnId: null, source: "qwen" });
      }
      if (provider === "claude") {
        const stopped = await claudeProvider.stopThread(threadId);
        if (!stopped) {
          const error = new Error("No active Claude Code turn for this thread");
          error.status = 409;
          throw error;
        }
        scheduleThreadSync("turn-stopped", 100);
        return json(res, 200, { stopped: true, threadId, turnId: null, source: "claude" });
      }
      if (windows) {
        const stopped = stopWindowsThread(threadId);
        if (!stopped) {
          const error = new Error("No active turn for this thread");
          error.status = 409;
          throw error;
        }
        scheduleThreadSync("turn-stopped", 100);
        return json(res, 200, { stopped: true, threadId, turnId: null, source: "windows-cli" });
      }
      const { turnId, source } = resolved;
      let result;
      try {
        result = await submitWrite(threadId, null, () => scopedWrite("turn/interrupt", { threadId, turnId }, requestScope));
      } catch (error) {
        if (isStaleTurnError(error)) error.status = 409;
        throw error;
      }
      if (client.getActiveTurn(threadId) === turnId) client.clearActiveTurn(threadId);
      scheduleThreadSync("turn-stopped", 100);
      return json(res, 200, { stopped: true, threadId, turnId, source, result });
    }
    if (req.method === "POST" && action === "archive") {
      const { archiveScope, provider: expected } = await body(req);
      const provider = archiveScope === undefined && expected === undefined
        ? await providerForThread(threadId) : await archiveProvider(threadId, expected);
      if (archiveScope !== undefined) {
        if (!["cloudex", "codex"].includes(archiveScope)) throw Object.assign(new Error("Invalid archiveScope"), { status: 422 });
        const local = provider !== "codex" || config.historySource === "cli-local";
        if (archiveScope !== (local ? "cloudex" : "codex")) {
          throw Object.assign(new Error("Archive scope changed"), { status: 409 });
        }
      }
      let tree;
      if (provider === "codex") {
        // A child can start or request input while the phone is showing confirmation.
        const source = await writableThread(threadId);
        descendantCache.delete(threadId);
        const root = threadsWithHierarchy(await listCodexThreads(false, true)).find(thread => thread.id === threadId);
        if (!root || source?.id !== threadId) throw Object.assign(new Error("Thread identity changed"), { status: 409 });
        assertWritableThread(root);
        tree = [source, ...flattenThreads([root])];
      } else {
        const { thread } = await cliProviders[provider].readThread(threadId);
        assertWritableThread(thread, threadId);
        if (archiveScope && thread.archiveScope) throw Object.assign(new Error("Thread is already archived"), { status: 409 });
        tree = [thread];
      }
      assertCanArchive(tree, await messageQueue.list(threadId), revision);
      if (archivingThreads.has(threadId)) throw Object.assign(new Error("会话正在归档"), { status: 409 });
      archivingThreads.add(threadId);
      let result, paused;
      try {
        paused = await messageQueue.update(threadId, { action: "pause" }, requestScope);
        assertCanArchive(tree, paused, revision);
        result = provider !== "codex" ? await cliProviders[provider].archiveThread(threadId)
          : config.historySource === "cli-local" ? await archiveCliThread(threadId)
          : await submitWrite(threadId, null, () => scopedWrite("thread/archive", { threadId }, requestScope));
      } catch (error) {
        // Never auto-resume on a failed or ambiguous archive. That could
        // dispatch pending prompts before the user reconciles the outcome.
        if (paused) error.queuePaused = true;
        throw error;
      } finally {
        archivingThreads.delete(threadId);
      }
      invalidateThreadList();
      scheduleThreadSync("thread-archived");
      return json(res, 200, result);
    }
  }
  return json(res, 404, { error: "Not found" });
}

const server = http.createServer((req, res) => {
  const url = new URL(req.url, `http://${req.headers.host || "localhost"}`);
  handle(req, res, url).catch((error) => errorResponse(res, error));
});

export async function startServer() {
  validateProviderCommands();
  if (!config.isLoopback && !config.authToken) {
    throw new Error("HOST is not loopback; set AUTH_TOKEN before exposing the controller");
  }
  if (hasCodexProvider() && config.historySource === "cli-local" && !supportsCompressedHistory) {
    console.warn("This Node.js runtime cannot read .jsonl.zst Codex sessions. Install Node.js 24 LTS to see compressed history.");
  }
  if (hasCodexProvider()) {
    const control = client.start();
    if (config.historySource !== "cli-local") await control;
    else {
      // Local history and SSE do not depend on the proxy. RPCs already
      // await its shared handshake. Windows must decide its CLI fallback first.
      const ready = control.catch(error => {
        console.warn(`Codex app-server control unavailable; local history will still be served: ${error.message}`);
      });
      if (isWindowsPlatform()) await ready;
    }
  }
  server.once("close", stopThreadSync);
  return server.listen(config.port, config.host, () => {
    startThreadSync();
    const { port } = server.address();
    printConnectionQRCode({ host: config.host, port, authToken: config.authToken });
    console.log(`Cloudex controller listening on http://${config.host}:${port}`);
    console.log(`Agent provider: ${config.agentProvider}`);
    console.log(`History source: ${config.historySource}`);
    if (config.historySource === "cli-local") console.log(`Codex sessions: ${config.codexSessionsDir}`);
    console.log(`Allowed file roots: ${config.fileRoots.join(", ")}`);
    if (config.authToken) console.log("HTTP auth: Bearer token enabled");
  });
}

process.on("SIGINT", async () => { stopThreadSync(); await qwenProvider.stop(); await claudeProvider.stop(); await client.stop(); server.close(); process.exit(0); });
process.on("SIGTERM", async () => { stopThreadSync(); await qwenProvider.stop(); await claudeProvider.stop(); await client.stop(); server.close(); process.exit(0); });

const entrypoint = process.argv[1] ? pathToFileURL(process.argv[1]).href : "";
if (import.meta.url === entrypoint) {
  startServer().catch((error) => {
    console.error(error.message);
    stopThreadSync();
    client.stop().catch(() => {});
    process.exitCode = 1;
  });
}
