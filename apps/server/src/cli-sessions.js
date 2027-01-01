import os from "node:os";
import fs from "node:fs/promises";
import { watch } from "node:fs";
import * as zlib from "node:zlib";
import path from "node:path";
import { commandActivity, editedFilesFromSections, editedPatchSections, isHiddenAgentMessage, nativeItem, redactCommand } from "./codex-items.js";
import { addIndexedAgentStates, indexedSessions, indexedTurns } from "./codex-history-index.js";
export { commandActivity } from "./codex-items.js";
import { mediaAttachments } from "./media-attachments.js";
import crypto from "node:crypto";
import { config } from "./config.js";
import { agentStatus, isInternalThread, recordAgentStates, threadRelationship } from "./thread-hierarchy.js";

export const supportsCompressedHistory = typeof zlib.createZstdDecompress === "function";
const UUID_RE = "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}";
const SESSION_FILE_RE = new RegExp(`^rollout-.*-(${UUID_RE})(?:_(${UUID_RE}))?\\.jsonl(?:\\.zst)?$`, "i");
const ARCHIVE_FILE = path.join(config.stateDir, "archived-cli-threads.json");
const SESSION_INDEX_FILE = path.join(config.codexHome || path.join(os.homedir(), ".codex"), "session_index.jsonl");
const ARCHIVED_SESSION_DIR = process.env.CODEX_ARCHIVED_SESSIONS_DIR || path.join(path.dirname(config.codexSessionsDir), "archived_sessions");
const threadSummaryCache = new Map();
const detailCaches = new Map();
const detailReads = new Map();
const summaryReads = new Map();
let sessionFileSnapshot = null;
let sessionScan = null;
let sessionInventoryVersion = 0;
let sessionWatchCount = 0;
let archiveWrite = Promise.resolve();
let sessionIndexSignature = "";
let sessionIndexNames = new Map();
let sessionIndexRead = null;

async function readSessionIndexNames() {
  if (sessionIndexRead) return sessionIndexRead;
  sessionIndexRead = loadSessionIndexNames().finally(() => { sessionIndexRead = null; });
  return sessionIndexRead;
}

async function loadSessionIndexNames() {
  try {
    const stat = await fs.stat(SESSION_INDEX_FILE);
    const signature = `${stat.dev}:${stat.ino}:${stat.ctimeMs}:${stat.mtimeMs}:${stat.size}`;
    if (signature === sessionIndexSignature) return sessionIndexNames;

    const names = new Map();
    const raw = await fs.readFile(SESSION_INDEX_FILE, "utf8");
    for (const line of raw.split("\n")) {
      const record = safeJson(line);
      const id = typeof record?.id === "string" ? record.id.trim() : "";
      const name = [record?.thread_name, record?.name, record?.title]
        .find((value) => typeof value === "string" && value.trim());
      if (id && name) names.set(id, name.trim());
    }
    sessionIndexSignature = signature;
    sessionIndexNames = names;
  } catch {
    sessionIndexSignature = "";
    sessionIndexNames = new Map();
  }
  return sessionIndexNames;
}

function timestampSeconds(value) {
  if (typeof value === "number") return value > 1_000_000_000_000 ? Math.floor(value / 1000) : value;
  const parsed = Date.parse(value || "");
  return Number.isFinite(parsed) ? Math.floor(parsed / 1000) : 0;
}

function timestampPrecise(value) {
  if (typeof value === "number") return value > 1_000_000_000_000 ? value / 1000 : value;
  const parsed = Date.parse(value || "");
  return Number.isFinite(parsed) ? parsed / 1000 : 0;
}

function lifecycleTime(value, recordedAt) {
  // Some Codex turn timestamps are truncated to seconds.
  const at = timestampPrecise(value);
  return !at || at === Math.floor(recordedAt) ? recordedAt : at;
}

function safeJson(line) {
  try { return JSON.parse(line); } catch { return null; }
}

function commandResult(output) {
  const value = String(output || "");
  const exitCodeMatch = value.match(/Process exited with code\s+(-?\d+)|Exit code:\s*(-?\d+)/i);
  const durationMatch = value.match(/Wall time:\s*([^\n\r]+)/i);
  const exitCode = exitCodeMatch ? Number(exitCodeMatch[1] ?? exitCodeMatch[2]) : null;
  let status = "completed";
  if (exitCode !== null) status = exitCode === 0 ? "completed" : "failed";
  else if (/Process running with session ID|Script running with cell ID/i.test(value)) status = "inProgress";
  return { status, exitCode, duration: durationMatch?.[1]?.trim() || null };
}

function jsStringProperty(source, property) {
  const escapedProperty = property.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const match = String(source || "").match(new RegExp(`(?:^|[,{\\s])['\"]?${escapedProperty}['\"]?\\s*:\\s*("(?:\\\\.|[^"\\\\])*"|'(?:\\\\.|[^'\\\\])*')`));
  if (!match) return null;
  const literal = match[1];
  if (literal.startsWith('"')) {
    try { return JSON.parse(literal); } catch { return null; }
  }
  return literal.slice(1, -1)
    .replace(/\\'/g, "'")
    .replace(/\\n/g, "\n")
    .replace(/\\r/g, "\r")
    .replace(/\\t/g, "\t")
    .replace(/\\\\/g, "\\");
}

function jsNumberProperty(source, property) {
  const escapedProperty = property.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const match = String(source || "").match(new RegExp(`(?:^|[,{\\s])['\"]?${escapedProperty}['\"]?\\s*:\\s*(\\d+)`));
  return match ? Number(match[1]) : null;
}

function jsAssignedString(source, variable) {
  const match = String(source || "").match(new RegExp(`\\b(?:const|let|var)\\s+${variable}\\s*=\\s*("(?:\\\\.|[^"\\\\])*")`));
  if (!match) return null;
  try { return JSON.parse(match[1]); } catch { return null; }
}

function nestedExecInvocation(input) {
  if (input && typeof input === "object") {
    const command = input.cmd || input.command || input.arguments?.cmd || input.arguments?.command;
    if (typeof command === "string" && command.trim()) return { type: "command", command };
    const patch = input.patch || input.arguments?.patch;
    if (typeof patch === "string") return { type: "edit", patch };
    const sessionId = input.session_id ?? input.sessionId ?? input.arguments?.session_id ?? input.arguments?.sessionId;
    if (Number.isFinite(Number(sessionId))) return { type: "resume", sessionId: Number(sessionId) };
  }
  const source = String(input || "");
  try {
    const parsed = JSON.parse(source);
    if (parsed && parsed !== input) return nestedExecInvocation(parsed);
  } catch { /* Legacy tool inputs are source snippets, not JSON. */ }
  if (/tools\.apply_patch\s*\(/.test(source)) {
    return { type: "edit", patch: jsAssignedString(source, "patch") || "" };
  }
  if (/tools\.exec_command\s*\(/.test(source)) {
    return { type: "command", command: jsStringProperty(source, "cmd") };
  }
  if (/tools\.write_stdin\s*\(/.test(source)) {
    return { type: "resume", sessionId: jsNumberProperty(source, "session_id") };
  }
  return null;
}

function outputParts(output) {
  if (typeof output === "string") return [output];
  if (!Array.isArray(output)) return [];
  return output.map((item) => item?.text || item?.value || item?.input_text || item?.output_text || "").filter(Boolean);
}

function embeddedResultObjects(output) {
  const objects = [];
  for (const part of outputParts(output)) {
    const candidates = [part.trim(), ...part.split("\n").map((line) => line.trim())];
    for (const candidate of candidates) {
      if (!candidate.startsWith("{") || !candidate.endsWith("}")) continue;
      try {
        const value = JSON.parse(candidate);
        if (value && typeof value === "object") objects.push(value);
      } catch { /* The output line is not a standalone JSON result. */ }
    }
  }
  return objects;
}

function customToolResult(output) {
  const text = outputParts(output).join("\n");
  const result = embeddedResultObjects(output).find((value) =>
    Number.isFinite(value.exit_code) || Number.isFinite(value.session_id) || Number.isFinite(value.wall_time_seconds));
  if (result) {
    const exitCode = Number.isFinite(result.exit_code) ? result.exit_code : null;
    return {
      status: exitCode === null ? "inProgress" : (exitCode === 0 ? "completed" : "failed"),
      exitCode,
      duration: Number.isFinite(result.wall_time_seconds) ? `${result.wall_time_seconds} seconds` : null,
      sessionId: Number.isFinite(result.session_id) ? result.session_id : null,
    };
  }
  return { ...commandResult(text), sessionId: null };
}

function textFromContent(content = []) {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  return content.map((item) => item.text || item.value || item.input_text || item.output_text || "").join("").trim();
}

function outputTextFromResponse(payload) {
  if (!payload) return "";
  if (typeof payload.message === "string") return payload.message;
  if (typeof payload.text === "string") return payload.text;
  return textFromContent(payload.content);
}

function threadNameFromPayload(payload) {
  const candidates = [
    payload?.thread?.name,
    payload?.thread?.title,
    payload?.name,
    payload?.title,
    payload?.thread_name,
    payload?.threadName,
  ];
  return candidates
    .map((value) => typeof value === "string" ? value.trim() : "")
    .find((value) => value && !["exec", "apply_patch"].includes(value.toLowerCase())) || null;
}

function errorFromPayload(error) {
  if (!error) return null;
  if (typeof error === "string") return { message: error };
  return {
    message: error.message || JSON.stringify(error),
    codexErrorInfo: error.codexErrorInfo || error.codex_error_info || error.code || error.type || null,
    additionalDetails: error.additionalDetails || error.additional_details || null,
  };
}

function itemPlainText(item) {
  if (!item) return "";
  if (item.type === "userMessage") return textFromContent(item.content);
  if (item.type === "commandExecution") return item.command || "";
  return item.text || "";
}

function addUniqueItem(turn, item) {
  if (!item?.text && !item?.attachments?.length && item.type !== "userMessage" && item.type !== "commandExecution") return;
  if (turn.items.some((existing) => existing.id === item.id)) return;
  const text = itemPlainText(item).trim();
  const duplicate = text && item.type !== "commandExecution"
    ? turn.items.find((existing) => existing.type === item.type && itemPlainText(existing).trim() === text)
    : null;
  if (duplicate) {
    if (item.type === "userMessage" && item.content?.some((part) => part.type === "image")) {
      duplicate.content = item.content;
    }
    return;
  }
  turn.items.push(item);
}

// A rollout can contain both a model input and the completed UI item. Keep
// the UI identity, even for two distinct steers with exactly the same text.
const completedItems = new WeakSet();
function reconcileItem(turn, item) {
  const index = turn.items.findLastIndex(candidate => candidate.id === item.id ||
    (candidate.type === item.type && !completedItems.has(candidate) &&
      (itemPlainText(candidate).trim() === itemPlainText(item).trim() ||
        item.type === "userMessage" && candidate.content.some(part => part.type === "image")
          && item.content.some(part => ["image", "localImage"].includes(part.type)))));
  if (index >= 0) turn.items[index] = item;
  else turn.items.push(item);
  completedItems.add(item);
}

const hiddenImages = new WeakMap();
function recordImages(state, turnId, item, createdAt, sourceId = item.id || item.call_id) {
  const hidden = isHiddenAgentMessage(item);
  const attachments = mediaAttachments(item);
  if (!hidden && !attachments.length) return;
  // An update for an older turn must not redirect subsequent untagged output.
  const turn = state.turnMap.get(turnId) || getOrCreateTurn(state, turnId, Math.floor(createdAt));
  const source = String(sourceId || turn.id);
  const id = source.endsWith("-images") ? source : `${source}-images`;
  const blocked = hiddenImages.get(turn);
  if (!hidden && !blocked?.has(id)) {
    addUniqueItem(turn, { type: "imageArtifact", id, attachments, createdAt });
    return;
  }
  // An ID-only restriction must block later echoes. Invalidate pages only
  // once the ID actually refers to an image, not for text-only tool output.
  if (blocked?.get(id)) return;
  const previous = turn.items.findIndex(other => other.type === "imageArtifact" && other.id === id);
  if (previous >= 0) turn.items.splice(previous, 1);
  const hasImage = previous >= 0 || attachments.length > 0;
  hiddenImages.set(turn, (blocked || new Map()).set(id, hasImage));
  if (hasImage) state.visibilityRevision = null;
}

const hiddenReplies = new WeakMap();
const replyFingerprint = text => crypto.createHash("sha256").update(text?.trim() || "").digest("hex");
function agentReply(state, turn, payload, item, completed = false) {
  const blocked = hiddenReplies.get(turn);
  const text = item.text?.trim();
  const fingerprint = () => replyFingerprint(text);
  if (isHiddenAgentMessage(payload)) {
    // A following response_item or task_complete can repeat the original text
    // without its display policy. Never reconstruct it from those echoes.
    hiddenReplies.set(turn, (blocked || new Set()).add(item.id).add(fingerprint()));
    state.visibilityRevision = null;
    turn.items = turn.items.filter(other => other.type !== "agentMessage" ||
      other.id !== item.id && other.text?.trim() !== text);
    if (state.agentPreview === text?.slice(0, 180)) state.agentPreview = null;
    return;
  }
  if (!text || text.startsWith("<turn_aborted>") || blocked?.has(item.id) || blocked?.has(fingerprint())) return;
  if (completed) reconcileItem(turn, item);
  else addUniqueItem(turn, item);
}

function removeCompactionSummary(state, compactionMessage) {
  const wrapper = String(compactionMessage || "");
  for (let turnIndex = state.turns.length - 1; turnIndex >= 0; turnIndex -= 1) {
    const turn = state.turns[turnIndex];
    for (let itemIndex = turn.items.length - 1; itemIndex >= 0; itemIndex -= 1) {
      const item = turn.items[itemIndex];
      if (item.type !== "agentMessage") continue;
      const text = itemPlainText(item).trim();
      if (!text) continue;
      const normalized = text.replace(/^\s+/, "");
      const looksLikeHandoff = /^(?:#+\s*|\*\*)?handoff summary\b/i.test(normalized);
      if (!looksLikeHandoff && !wrapper.includes(text)) continue;
      turn.items.splice(itemIndex, 1);
      turn.compressed = true;
      return;
    }
  }
  const currentTurn = state.currentTurnId ? state.turnMap.get(state.currentTurnId) : null;
  if (currentTurn) currentTurn.compressed = true;
}

function previewFromTurns(turns) {
  for (const turn of turns) {
    for (const item of turn.items || []) {
      if (item.type === "userMessage") {
        const text = textFromContent(item.content).trim();
        if (text) return text.slice(0, 180);
      }
    }
  }
  const firstAssistant = turns.flatMap((turn) => turn.items || []).find((item) => item.type === "agentMessage" && item.text);
  return firstAssistant?.text?.slice(0, 180) || "未命名对话";
}

function getOrCreateTurn(state, turnId, timestamp = 0) {
  const id = turnId || state.currentTurnId || `turn-${state.turns.length + 1}`;
  let turn = state.turnMap.get(id);
  if (!turn) {
    turn = {
      id,
      items: [],
      itemsView: "full",
      status: "inProgress",
      error: null,
      startedAt: timestamp || state.createdAt || 0,
      completedAt: null,
      durationMs: null,
    };
    state.turnMap.set(id, turn);
    state.turns.push(turn);
  }
  state.currentTurnId = id;
  return turn;
}

function statusFromTurns(turns, updatedAt) {
  const latest = turns[turns.length - 1];
  if (!latest) return { type: "idle" };
  if (latest.status === "inProgress") {
    const ageSeconds = Math.floor(Date.now() / 1000) - (updatedAt || latest.startedAt || 0);
    return ageSeconds <= config.activeStaleSeconds ? { type: "active" } : { type: "idle" };
  }
  return { type: "idle" };
}

function usageFromPayload(payload, timestamp) {
  const info = payload?.info || {};
  const total = info.total_token_usage || null;
  const last = info.last_token_usage || null;
  if (!total && !last && !payload?.rate_limits) return null;
  return {
    total,
    last,
    modelContextWindow: info.model_context_window || null,
    rateLimits: payload.rate_limits || null,
    updatedAt: timestamp,
  };
}

function recordAgentTurn(state, turn, createdAt, completedAt) {
  // An index may identify the child only after its rollout has been cached.
  // The parent's copied lifecycle is never evidence of this child's status.
  if (state.identityCreatedAt && createdAt < state.identityCreatedAt) return;
  state.agentLastTurnId = turn.id;
  state.agentStatusUpdatedAt = lifecycleTime(completedAt, createdAt);
}

function parseSessionLine(state, record) {
  if (!record) return;
  const timestamp = timestampSeconds(record.timestamp);
  const createdAt = timestampPrecise(record.timestamp) || timestamp;
  if (timestamp) {
    state.createdAt ||= timestamp;
    state.updatedAt = Math.max(state.updatedAt || 0, timestamp);
  }

  const payload = record.payload || {};
  if (record.type === "compacted") {
    // Codex writes its internal handoff summary as an assistant final_answer
    // immediately before the compaction record. It is model context, not a
    // user-facing reply, so remove it while keeping every earlier turn/item.
    removeCompactionSummary(state, payload.message);
    return;
  }
  if (record.type === "session_meta") {
    // fork_turns=all copies the ancestor's session_meta after the new child's
    // own metadata. Its messages remain history, but its identity is not ours.
    if (payload.id && state.id && payload.id !== state.id) return;
    state.identityCreatedAt ||= createdAt;
    state.sessionId = payload.session_id || payload.id || state.sessionId || state.id;
    state.cwd = payload.cwd || state.cwd;
    state.name = threadNameFromPayload(payload) || state.name;
    state.cliVersion = payload.cli_version || payload.cliVersion || state.cliVersion;
    state.source = payload.source || payload.originator || state.source;
    state.modelProvider = payload.model_provider || payload.modelProvider || state.modelProvider;
    state.historyMode = payload.history_mode || payload.historyMode || state.historyMode;
    state.threadSource = payload.thread_source || payload.threadSource || state.threadSource;
    state.attachedToThreadId = payload.attached_thread_parent_id || payload.attached_to_thread_id || payload.attachedToThreadId || state.attachedToThreadId;
    if (isInternalThread(state)) return;
    Object.assign(state, threadRelationship({ ...payload, source: state.source, threadSource: state.threadSource }));
    return;
  }

  if (record.type === "turn_context") {
    const turnId = payload.turn_id || payload.turnId;
    const turn = getOrCreateTurn(state, turnId, timestamp);
    state.cwd = payload.cwd || state.cwd;
    turn.startedAt ||= timestamp;
    recordAgentTurn(state, turn, createdAt);
    return;
  }

  if (record.type === "response_item") {
    const metadataTurnId = payload.internal_chat_message_metadata_passthrough?.turn_id;
    // Model response metadata may carry an internal ID, not an app-server
    // turn ID. Keep those items in the task established by lifecycle events.
    const turnId = state.turnMap.has(metadataTurnId)
      ? metadataTurnId
      : state.currentTurnId || metadataTurnId;
    if (payload.type !== "message") {
      recordImages(state, payload.turn_id || payload.turnId || turnId, payload, createdAt, payload.call_id || payload.id);
    }
    if (payload.type === "custom_tool_call" && ["exec", "exec_command"].includes(payload.name)) {
      const invocation = nestedExecInvocation(payload.input);
      if (invocation?.type === "command" && invocation.command) {
        const turn = getOrCreateTurn(state, turnId, timestamp);
        const item = {
          type: "commandExecution",
          id: payload.call_id || payload.id || `${turn.id}-command-${turn.items.length}`,
          command: redactCommand(invocation.command).trim(),
          activity: commandActivity(invocation.command),
          status: "inProgress",
          exitCode: null,
          duration: null,
          createdAt,
        };
        addUniqueItem(turn, item);
        if (payload.call_id) state.toolCallMap.set(payload.call_id, item);
      } else if (invocation?.type === "edit") {
        const turn = getOrCreateTurn(state, turnId, timestamp);
        const diff = editedPatchSections(invocation.patch);
        const item = {
          type: "commandExecution",
          id: payload.call_id || payload.id || `${turn.id}-edit-${turn.items.length}`,
          command: editedFilesFromSections(diff),
          diff,
          activity: "edited",
          status: "inProgress",
          exitCode: null,
          duration: null,
          createdAt,
        };
        addUniqueItem(turn, item);
        if (payload.call_id) state.toolCallMap.set(payload.call_id, item);
      } else if (invocation?.type === "resume" && invocation.sessionId !== null) {
        const item = state.sessionCommandMap.get(invocation.sessionId);
        if (item && payload.call_id) state.toolCallMap.set(payload.call_id, item);
      }
      return;
    }
    if (payload.type === "custom_tool_call" && payload.name === "apply_patch") {
      const turn = getOrCreateTurn(state, turnId, timestamp);
      const diff = editedPatchSections(payload.input);
      const item = {
        type: "commandExecution",
        id: payload.call_id || payload.id || `${turn.id}-edit-${turn.items.length}`,
        command: editedFilesFromSections(diff),
        diff,
        activity: "edited",
        status: "inProgress",
        exitCode: null,
        duration: null,
        createdAt,
      };
      addUniqueItem(turn, item);
      if (payload.call_id) state.toolCallMap.set(payload.call_id, item);
      return;
    }
    if (payload.type === "custom_tool_call_output") {
      const item = state.toolCallMap.get(payload.call_id);
      if (item) {
        const result = customToolResult(payload.output);
        item.status = result.status;
        item.exitCode = result.exitCode;
        item.duration = result.duration || item.duration;
        if (result.sessionId !== null) state.sessionCommandMap.set(result.sessionId, item);
      }
      return;
    }
    if (payload.type === "function_call" && ["exec_command", "exec", "shell", "shell_command"].includes(payload.name)) {
      const args = typeof payload.arguments === "object"
        ? payload.arguments
        : (safeJson(payload.arguments) || {});
      const command = redactCommand(args.cmd || args.command || args.input).trim();
      if (!command) return;
      const turn = getOrCreateTurn(state, turnId, timestamp);
      const item = {
        type: "commandExecution",
        id: payload.call_id || payload.id || `${turn.id}-command-${turn.items.length}`,
        command,
        activity: commandActivity(command),
        status: "inProgress",
        exitCode: null,
        duration: null,
        createdAt,
      };
      addUniqueItem(turn, item);
      if (payload.call_id) state.toolCallMap.set(payload.call_id, item);
      return;
    }
    if (payload.type === "function_call_output") {
      const item = state.toolCallMap.get(payload.call_id);
      if (item) Object.assign(item, commandResult(payload.output));
      return;
    }
    if (payload.type === "message" && payload.role === "user") {
      // New rollouts store user input alongside injected instructions.
      // Only explicitly tagged user text and images belong in the chat.
      const kinds = payload.internal_chat_message_metadata_passthrough?.content_item_kinds || [];
      const content = (payload.content || []).flatMap((part, index) => {
        if (kinds[index] === "user.text") return [{ type: "text", text: part.text || "" }];
        if (kinds[index] === "user.image") return [{
          type: "image", name: `图片 ${index + 1}`, path: part.path || null,
          url: part.image_url || null,
        }];
        return [];
      });
      if (!content.some((part) => part.type === "image" || part.text?.trim())) return;
      const turn = getOrCreateTurn(state, turnId, timestamp);
      addUniqueItem(turn, {
        type: "userMessage",
        id: payload.id || `${turn.id}-user-${turn.items.length}`,
        content,
        createdAt,
      });
      return;
    }
    if (payload.type !== "message" || payload.role !== "assistant") return;
    const text = outputTextFromResponse(payload);
    if (!text && !isHiddenAgentMessage(payload)) return;
    const turn = getOrCreateTurn(state, turnId, timestamp);
    agentReply(state, turn, payload, {
      type: "agentMessage",
      id: payload.id || `${turn.id}-${payload.role}-${turn.items.length}`,
      text,
      phase: payload.phase || null,
      createdAt,
    });
    return;
  }

  if (record.type !== "event_msg") return;
  state.name = threadNameFromPayload(payload) || state.name;
  if (payload.type === "item_completed") {
    const completed = payload.item || {};
    if (["UserMessage", "userMessage", "AgentMessage", "agentMessage", "Plan", "plan"].includes(completed.type)) {
      const turn = getOrCreateTurn(state, payload.turn_id || payload.turnId, timestamp);
      const type = completed.type[0].toLowerCase() + completed.type.slice(1);
      const basic = { type, id: completed.id || `${turn.id}-${type}-${turn.items.length}`,
        createdAt: timestampPrecise(payload.started_at_ms) || createdAt };
      if (type === "userMessage") {
        const content = (completed.content || []).map(part => part.type === "local_image" ? { ...part, type: "localImage" } : part);
        reconcileItem(turn, { ...basic, clientId: completed.client_id ?? completed.clientId, content });
      } else {
        const item = { ...basic, text: outputTextFromResponse(completed), phase: completed.phase };
        if (type === "agentMessage") agentReply(state, turn, completed, item, true);
        else addUniqueItem(turn, item);
      }
      return;
    }
    if (["CommandExecution", "commandExecution", "Reasoning", "reasoning"].includes(completed.type)) {
      const type = completed.type[0].toLowerCase() + completed.type.slice(1);
      const argv = completed.command;
      const command = Array.isArray(argv) ? (argv.length === 3 && ["-lc", "-c"].includes(argv[1]) ? argv[2] : argv.join(" ")) : argv;
      const item = nativeItem({ type, id: completed.id, command, createdAt, status: completed.status,
        exitCode: completed.exit_code ?? completed.exitCode, summary: completed.summary_text ?? completed.summary,
        durationMs: completed.durationMs }, payload.started_at_ms, payload.completed_at_ms);
      if (item) {
        const turn = getOrCreateTurn(state, payload.turn_id || payload.turnId, timestamp);
        if (type === "commandExecution") reconcileItem(turn, item);
        else if (!turn.items.some(existing => existing.id === item.id)) turn.items.push(item);
      }
      return;
    }
    if (["SubAgentActivity", "subAgentActivity", "CollabAgentToolCall", "collabAgentToolCall"].includes(completed.type)) {
      state.subagentStates ||= Object.create(null);
      const updatedAt = timestampPrecise(payload.completed_at_ms ?? payload.completedAtMs) || createdAt;
      recordAgentStates(state.subagentStates, completed, updatedAt, config.activeStaleSeconds);
      return;
    }
    const turnId = payload.turn_id || payload.turnId;
    recordImages(state, turnId, completed, createdAt);
    if (!["McpToolCall", "mcpToolCall", "FileChange", "fileChange"].includes(completed.type)) return;
    const turn = state.turnMap.get(turnId) || getOrCreateTurn(state, turnId, timestamp);
    if (["McpToolCall", "mcpToolCall"].includes(completed.type)) {
      addUniqueItem(turn, {
        type: "commandExecution",
        id: completed.id || `${turn.id}-mcp-${turn.items.length}`,
        command: `${completed.server || "MCP"}.${completed.tool || "tool"}`,
        activity: "ran",
        status: completed.status || "completed",
        createdAt,
      });
    } else {
      const changes = Array.isArray(completed.changes) ? completed.changes
        : Object.entries(completed.changes || {}).map(([file, change]) => ({
          path: file, kind: { type: change.type }, diff: change.unified_diff ?? change.content,
        }));
      if (!changes.length) return;
      const edit = nativeItem({ type: "fileChange", id: completed.id || `${turn.id}-edit-${turn.items.length}`,
        changes, status: completed.status || "completed", createdAt }, payload.started_at_ms, payload.completed_at_ms);
      const existing = turn.items.findLastIndex(item => item.activity === "edited" && !completedItems.has(item)
        && edit.diff.some(file => item.command?.includes(file.name))
        && (item.status === "inProgress" || Math.abs((item.createdAt || 0) - createdAt) < 10));
      if (existing >= 0) {
        if (!edit.diff.some(file => file.lines.length)) edit.diff = turn.items[existing].diff;
        turn.items[existing] = edit;
      } else addUniqueItem(turn, edit);
      completedItems.add(edit);
    }
    return;
  }
  if (payload.type === "token_count") {
    state.usage = usageFromPayload(payload, timestamp);
    return;
  }
  if (payload.type === "thread_settings_applied") {
    const settings = payload.thread_settings || {};
    state.cwd = settings.cwd || state.cwd;
    state.model = settings.model || state.model;
    state.modelProvider = settings.model_provider_id || state.modelProvider;
    return;
  }
  if (payload.type === "task_started") {
    const turn = getOrCreateTurn(state, payload.turn_id, timestampSeconds(payload.started_at) || timestamp);
    recordAgentTurn(state, turn, createdAt);
    turn.status = "inProgress";
    turn.startedAt = timestampSeconds(payload.started_at) || turn.startedAt || timestamp;
    turn.completedAt = null;
    turn.error = null;
    return;
  }
  if (payload.type === "task_complete") {
    const turn = getOrCreateTurn(state, payload.turn_id, timestampSeconds(payload.started_at) || timestamp);
    recordAgentTurn(state, turn, createdAt, payload.completed_at);
    turn.completedAt = timestampSeconds(payload.completed_at) || timestamp;
    turn.durationMs = payload.duration_ms ?? turn.durationMs;
    turn.error = errorFromPayload(payload.error);
    turn.status = turn.error ? "failed" : "completed";
    if (payload.last_agent_message) {
      agentReply(state, turn, payload, {
        type: "agentMessage",
        id: `${turn.id}-last-agent-message`,
        text: String(payload.last_agent_message),
        phase: "final_answer",
        createdAt: timestampPrecise(payload.completed_at) || createdAt,
      });
    }
    return;
  }
  if (payload.type === "turn_aborted") {
    const turn = getOrCreateTurn(state, payload.turn_id, timestampSeconds(payload.started_at) || timestamp);
    recordAgentTurn(state, turn, createdAt, payload.completed_at);
    turn.completedAt = timestampSeconds(payload.completed_at) || timestamp;
    turn.durationMs = payload.duration_ms ?? turn.durationMs;
    turn.status = "interrupted";
    return;
  }
  if (payload.type === "user_message") {
    const turn = getOrCreateTurn(state, payload.turn_id || state.currentTurnId, timestamp);
    const text = payload.message || "";
    addUniqueItem(turn, {
      type: "userMessage",
      id: `${turn.id}-event-user-${turn.items.length}`,
      content: [{ type: "text", text }],
      createdAt,
    });
    return;
  }
  if (payload.type === "agent_message") {
    const turn = getOrCreateTurn(state, payload.turn_id || state.currentTurnId, timestamp);
    agentReply(state, turn, payload, {
      type: "agentMessage",
      id: `${turn.id}-event-agent-${turn.items.length}`,
      text: payload.message || "",
      phase: payload.phase || "commentary",
      createdAt,
    });
  }
}

export function threadIdFromPath(filePath) {
  const match = path.basename(filePath).match(SESSION_FILE_RE);
  return match?.[1] || null;
}

export function isContinuationPath(filePath) {
  return Boolean(path.basename(filePath).match(SESSION_FILE_RE)?.[2]);
}

function segmentId(file) {
  const match = path.basename(file).match(SESSION_FILE_RE);
  return match[2] || match[1];
}

function segmentOrder(left, right) {
  return Number(isContinuationPath(left)) - Number(isContinuationPath(right))
    || path.basename(left).localeCompare(path.basename(right)) || left.localeCompare(right);
}

export async function findSessionFiles(root = config.codexSessionsDir) {
  const cached = root === config.codexSessionsDir && sessionWatchCount > 0;
  if (cached && sessionFileSnapshot?.version === sessionInventoryVersion
    && Date.now() - sessionFileSnapshot.scannedAt < 1000) return [...sessionFileSnapshot.files];
  if (root === config.codexSessionsDir && sessionScan) return sessionScan;
  const scanning = scanSessionFiles(root);
  if (root !== config.codexSessionsDir) return scanning;
  sessionScan = scanning.finally(() => { sessionScan = null; });
  return sessionScan;
}

async function scanSessionFiles(root) {
  const version = sessionInventoryVersion;
  const results = [];
  async function walk(dir) {
    let entries = [];
    try { entries = await fs.readdir(dir, { withFileTypes: true }); } catch { return; }
    await Promise.all(entries.map(async (entry) => {
      const fullPath = path.join(dir, entry.name);
      if (entry.isDirectory()) return walk(fullPath);
      if (entry.isFile() && threadIdFromPath(fullPath)) results.push(fullPath);
    }));
  }
  await Promise.all([walk(root), ...(root === config.codexSessionsDir ? [walk(ARCHIVED_SESSION_DIR)] : [])]);
  // Rotation can briefly expose both copies of a single segment.
  const paths = new Set(results);
  const files = results.filter(file => !file.endsWith(".zst") || !paths.has(file.slice(0, -4)));
  if (root === config.codexSessionsDir) {
    const byId = new Map();
    for (const file of files) {
      const id = threadIdFromPath(file);
      if (!byId.has(id)) byId.set(id, []);
      byId.get(id).push(file);
    }
    const bySegment = new Map();
    for (const file of files) {
      const segment = segmentId(file);
      bySegment.set(segment, bySegment.has(segment) ? null : file);
    }
    sessionFileSnapshot = { version, scannedAt: Date.now(), files: new Set(files), byId, bySegment };
  }
  return files;
}

export async function readCliThread(filePath, { names, ...options } = {}) {
  const result = await readRollout(filePath, options);
  const name = (names === undefined ? await readSessionIndexNames() : names)?.get(result.thread.id);
  return name ? { ...result, thread: { ...result.thread, name } } : result;
}

async function readRollout(filePath, { includeTurns = true, indexedChild } = {}) {
  const files = [...(Array.isArray(filePath) ? filePath : [filePath])].sort(segmentOrder);
  const reads = includeTurns ? detailReads : summaryReads;
  const key = files[0];
  const signature = indexedChild ? JSON.stringify([files, indexedChild]) : files.join("\n");
  const previous = reads.get(key);
  if (previous?.signature === signature) return previous.reading;
  const reading = (previous?.reading.catch(() => {}) || Promise.resolve())
    .then(() => readCliThreadUnqueued(files, includeTurns, indexedChild))
    .finally(() => { if (reads.get(key)?.reading === reading) reads.delete(key); });
  reads.set(key, { signature, reading });
  return reading;
}

const summaryItems = new Set(["SubAgentActivity", "subAgentActivity", "CollabAgentToolCall", "collabAgentToolCall",
  "UserMessage", "userMessage", "AgentMessage", "agentMessage"]);

function parseSummaryLine(state, record) {
  const payload = record?.payload || {};
  if (record?.type === "response_item") {
    if (payload.type !== "message") return;
    if (payload.role === "user" && state.userPreview) return;
    if (payload.role === "assistant" && (state.userPreview || state.agentPreview) && !isHiddenAgentMessage(payload)) return;
  } else if (record?.type === "event_msg") {
    if (payload.type === "item_completed" && !summaryItems.has(payload.item?.type)) return;
    if (payload.type === "user_message" && state.userPreview) return;
    if (payload.type === "agent_message" && (state.userPreview || state.agentPreview) && !isHiddenAgentMessage(payload)) return;
  }
  parseSessionLine(state, record);
  const turn = state.turnMap.get(state.currentTurnId);
  for (const item of turn?.items || []) {
    if (item.type === "userMessage") state.userPreview ||= textFromContent(item.content).trim().slice(0, 180);
    if (item.type === "agentMessage") state.agentPreview ||= item.text?.slice(0, 180);
  }
  // Lists need metadata and lifecycle state, not retained tool output or message bodies.
  if (turn) turn.items = [];
}

// Only skip headers whose canonical structure is already complete. Unusual key
// orders and message records still go through JSON.parse below.
function skipSummaryRecord(bytes) {
  const prefix = bytes.subarray(0, 1024).toString("utf8");
  const header = prefix.match(
    /^\s*\{\s*"timestamp"\s*:\s*"(?:\\.|[^"\\])*"\s*,\s*"type"\s*:\s*"([^"\\]*)"\s*,\s*"payload"\s*:\s*\{\s*"type"\s*:\s*"([^"\\]*)"/);
  if (header?.[1] === "response_item") return header[2] !== "message";
  if (header?.[1] !== "event_msg" || header[2] !== "item_completed") return false;
  const type = prefix.match(/"item"\s*:\s*\{\s*"type"\s*:\s*"([^"\\]*)"/)?.[1];
  return type !== undefined && !summaryItems.has(type);
}

async function appendMatches(filePath, previous) {
  // ponytail: sample the original header and append boundary. Detect arbitrary
  // edits in the middle only if the writer supplies a revision or an index.
  const handle = await fs.open(filePath, "r");
  try {
    for (const [position, expected] of [[0, previous.head], [previous.position - previous.tail.length, previous.tail]]) {
      const actual = Buffer.allocUnsafe(expected.length);
      const { bytesRead } = await handle.read(actual, 0, actual.length, position);
      if (bytesRead !== actual.length || !actual.equals(expected)) return false;
    }
    return true;
  } finally { await handle.close(); }
}

async function* sessionChunks(handle, compressed, start, size, chunkSize = 256 * 1024) {
  if (compressed) {
    if (!supportsCompressedHistory) throw new Error("Compressed Codex history needs Zstandard support. Use Node.js 24 LTS.");
    const input = handle.createReadStream({ autoClose: false, highWaterMark: chunkSize });
    const output = input.pipe(zlib.createZstdDecompress({ chunkSize }));
    input.on("error", error => output.destroy(error));
    try { yield* output; }
    finally { input.destroy(); }
    return;
  }
  const bytes = Buffer.allocUnsafe(Math.min(chunkSize, Math.max(1, size - start)));
  while (start < size) {
    const { bytesRead } = await handle.read(bytes, 0, Math.min(bytes.length, size - start), start);
    if (!bytesRead) break;
    start += bytesRead;
    yield bytes.subarray(0, bytesRead);
  }
}

async function parseSessionFile(state, filePath, stat, previous, includeTurns, endByte) {
  const start = previous?.position || 0;
  const handle = await fs.open(filePath, "r");
  try {
    let position = start;
    let offset = previous?.offset || 0;
    let fragments = previous?.fragments || [];
    let fragmentBytes = previous?.fragmentBytes || 0;
    let skipping = previous?.skipping || false;
    let head = previous?.head;
    let tail = previous?.tail;
    let ordinal = previous?.ordinal || 0;
    let firstVisible = previous?.firstVisible || 0;
    let header = previous?.header;
    const parse = record => {
      // The subagent header precedes an optional copy of its parent's context.
      const boundary = record?.payload?.subagent_history_start_ordinal;
      if (!ordinal) header = forkHeader(filePath, record);
      if (!ordinal && record?.type === "session_meta" && Number.isSafeInteger(boundary) && boundary > 0) firstVisible = boundary;
      if (includeTurns) parseSessionLine(state, record);
      else parseSummaryLine(state, record);
    };
    for await (const bytes of sessionChunks(handle, filePath.endsWith(".zst"), start, endByte ?? stat.size)) {
      const chunk = endByte ? bytes.subarray(0, endByte - position) : bytes;
      position += chunk.length;
      head ||= Buffer.from(chunk.subarray(0, 4096));
      tail = Buffer.from(chunk.subarray(Math.max(0, chunk.length - 256)));
      let from = 0;
      let newline;
      while ((newline = chunk.indexOf(10, from)) >= 0) {
        const end = chunk.subarray(from, newline);
        if (ordinal >= firstVisible && !skipping && (includeTurns || fragments.length || !skipSummaryRecord(end))) {
          const line = fragments.length ? Buffer.concat([...fragments, end], fragmentBytes + end.length) : end;
          parse(safeJson(line.toString("utf8")));
        }
        ordinal++;
        offset = position - chunk.length + newline + 1;
        fragments = [];
        fragmentBytes = 0;
        skipping = false;
        from = newline + 1;
      }
      if (from < chunk.length) {
        if (ordinal < firstVisible) skipping = true;
        else if (!includeTurns && !fragmentBytes && !skipping) skipping = skipSummaryRecord(chunk.subarray(from));
        if (!skipping) {
          fragments.push(Buffer.from(chunk.subarray(from)));
          fragmentBytes += chunk.length - from;
        }
      }
      if (position === endByte) break;
    }
    // Some complete rollouts omit the final newline. A partial JSON record
    // (including a split UTF-8 character) stays uncommitted until the next read.
    if (fragmentBytes && /}\s*$/.test(fragments.at(-1).toString("utf8"))) {
      const record = safeJson(Buffer.concat(fragments, fragmentBytes).toString("utf8"));
      if (record) {
        parse(record);
        ordinal++;
        offset = position;
        fragments = [];
        fragmentBytes = 0;
      }
    }
    return { offset, position, fragments, fragmentBytes, skipping, ordinal, firstVisible, header,
      head: head || Buffer.alloc(0), tail: tail || Buffer.alloc(0) };
  } finally {
    await handle.close();
  }
}

function sessionState(id, updatedAt) {
  return {
    id, cwd: null, cliVersion: null, source: "codex-cli", modelProvider: null, model: null,
    historyMode: "legacy", threadSource: "cli-local", sessionId: id, createdAt: 0, updatedAt,
    currentTurnId: null, turnMap: new Map(), toolCallMap: new Map(), sessionCommandMap: new Map(),
    turns: [], usage: null,
  };
}

async function readCliThreadUnqueued(files, includeTurns, indexedChild) {
  const idFromPath = threadIdFromPath(files[0]);
  const fileStats = await Promise.all(files.map(async (filePath) => ({
    filePath, stat: await fs.stat(filePath),
  })));
  const latest = fileStats.at(-1);
  const updatedAt = Math.max(...fileStats.map(({ stat }) => stat.mtimeMs / 1000));
  const syncRevision = fileStats.map(({ stat }) => `${stat.dev}:${stat.ino}:${stat.ctimeMs}:${stat.mtimeMs}:${stat.size}`).join("|");
  const detailCache = (includeTurns ? detailCaches : threadSummaryCache).get(files[0]);
  let reusable = detailCache?.files.length <= files.length
    && detailCache.files.every((cached, index) => {
      const { filePath, stat } = fileStats[index];
      return cached.filePath === filePath && cached.ino === stat.ino && cached.dev === stat.dev
        && (index === detailCache.files.length - 1 && !filePath.endsWith(".zst") && stat.size > cached.size
          || stat.size === cached.size && stat.mtimeMs === cached.mtimeMs && stat.ctimeMs === cached.ctimeMs);
    });
  if (reusable) {
    const growing = fileStats.find(({ stat }, index) => detailCache.files[index] && stat.size > detailCache.files[index].size);
    if (growing) reusable = await appendMatches(growing.filePath, detailCache.files[fileStats.indexOf(growing)]);
  }
  const state = reusable ? detailCache.state : sessionState(idFromPath, updatedAt);
  const cachedFiles = [];
  for (const [index, { filePath, stat }] of fileStats.entries()) {
    const previous = reusable ? detailCache.files[index] : null;
    const parsed = !previous || stat.size > previous.size
      ? await parseSessionFile(state, filePath, stat, previous, includeTurns)
      : previous;
    cachedFiles.push({ ...parsed, filePath, ino: stat.ino, dev: stat.dev,
      size: stat.size, mtimeMs: stat.mtimeMs, ctimeMs: stat.ctimeMs });
  }
  const cache = includeTurns ? detailCaches : threadSummaryCache;
  cache.delete(files[0]);
  const unchanged = reusable && cachedFiles.every((file, index) => file.size === detailCache.files[index]?.size);
  const retainedBytes = includeTurns ? unchanged ? detailCache.retainedBytes
    : historyBytes(state.turns) + state.toolCallMap.size * 128 + cachedFiles.reduce((sum, file) => sum + file.fragmentBytes, 0) : 0;
  cache.set(files[0], { files: cachedFiles, state, retainedBytes });
  if (includeTurns) {
    // ponytail: four histories / about 128 MiB of retained items, keeping at least the
    // current history so a large active thread still gets incremental reads.
    // Use an indexed store if one parsed history becomes too large for memory.
    let bytes = [...cache.values()].reduce((sum, entry) => sum + entry.retainedBytes, 0);
    while (cache.size > 1 && (cache.size > 4 || bytes > 128 * 1024 * 1024)) {
      const key = cache.keys().next().value;
      bytes -= cache.get(key).retainedBytes;
      cache.delete(key);
    }
  }
  // A fresh file can be observed halfway through its first session_meta.
  // Keep the fragments above, but don't publish or write to an unidentified root.
  if (state.identityCreatedAt == null && !state.turns.length) {
    throw Object.assign(new Error("CLI session metadata is not ready"), { status: 409 });
  }
  const createdAt = state.createdAt || fileStats[0].stat.birthtimeMs / 1000 || state.updatedAt;
  const recencyAt = Math.max(state.updatedAt || 0, updatedAt);
  const isSubagent = !isInternalThread(state) && Boolean(state.isSubagent || indexedChild);
  const activityTurns = isSubagent ? state.agentLastTurnId ? [state.turnMap.get(state.agentLastTurnId)] : [] : state.turns;
  const thread = {
    id: state.id,
    extra: null,
    sessionId: state.parentThreadId ? state.sessionId : indexedChild?.sessionId || state.sessionId || state.id,
    forkedFromId: null,
    parentThreadId: state.parentThreadId || indexedChild?.parentThreadId || null,
    ...(state.attachedToThreadId ? { attachedToThreadId: state.attachedToThreadId } : {}),
    preview: includeTurns ? previewFromTurns(state.turns) : state.userPreview || state.agentPreview || "未命名对话",
    ephemeral: false,
    isPinned: false,
    historyMode: state.historyMode,
    modelProvider: state.modelProvider,
    model: state.model,
    createdAt,
    updatedAt: recencyAt,
    syncRevision,
    recencyAt,
    status: statusFromTurns(activityTurns, recencyAt),
    path: latest.filePath,
    cwd: state.cwd || "未指定项目目录",
    cliVersion: state.cliVersion,
    source: state.source || "codex-cli",
    canAcceptDirectInput: !isSubagent,
    threadSource: isSubagent ? "subagent" : state.threadSource || "cli-local",
    agentNickname: state.agentNickname || indexedChild?.agentNickname || null,
    agentRole: state.agentRole || indexedChild?.agentRole || null,
    agentPath: state.agentPath || indexedChild?.agentPath || null,
    ...(isSubagent ? {
      agentStatus: activityTurns.at(-1)?.status === "inProgress"
        ? statusFromTurns(activityTurns, recencyAt).type === "active" ? "active" : "unknown"
        : activityTurns.length ? agentStatus(activityTurns.at(-1).status) : "pending",
      _agentStatusUpdatedAt: state.agentStatusUpdatedAt || state.updatedAt || createdAt,
    } : {}),
    _subagentStates: state.subagentStates || {},
    _statusFromHistory: true,
    gitInfo: null,
    name: state.name || null,
    usage: state.usage,
    ...(includeTurns ? { turns: state.turns } : {}),
  };
  // Recompute only after a display restriction. Appending ordinary output
  // must not invalidate earlier pages or require a scan of the whole thread.
  if (includeTurns && state.visibilityRevision === null) {
    const hidden = [];
    for (const turn of state.turns) {
      const replies = hiddenReplies.get(turn), images = hiddenImages.get(turn);
      if (!replies && !images) continue;
      const ids = [...images || []].filter(([, hasImage]) => hasImage).map(([id]) => id);
      if (replies || ids.length) hidden.push([turn.id, [...replies || []].sort(), ids.sort()]);
    }
    state.visibilityRevision = crypto.hash("sha256", JSON.stringify(hidden), "base64url");
  }
  return { thread, turns: includeTurns ? state.turns : [],
    ...(state.visibilityRevision ? { visibilityRevision: state.visibilityRevision } : {}) };
}

function historyBytes(value) {
  if (typeof value === "string") return value.length * 2;
  if (!value || typeof value !== "object") return 0;
  return 64 + Object.values(value).reduce((bytes, child) => bytes + historyBytes(child), 0);
}

export async function readArchiveSet() {
  try {
    const data = JSON.parse(await fs.readFile(ARCHIVE_FILE, "utf8"));
    return new Set(Array.isArray(data.archivedThreadIds) ? data.archivedThreadIds : []);
  } catch (error) {
    if (error.code === "ENOENT") return new Set();
    throw error;
  }
}

export async function writeArchiveSet(archiveSet) {
  await fs.mkdir(path.dirname(ARCHIVE_FILE), { recursive: true });
  const temporaryFile = `${ARCHIVE_FILE}.${process.pid}.${crypto.randomUUID()}.tmp`;
  try {
    await fs.writeFile(temporaryFile, JSON.stringify({
      archivedThreadIds: [...archiveSet].sort(),
      updatedAt: new Date().toISOString(),
    }, null, 2));
    await fs.rename(temporaryFile, ARCHIVE_FILE);
  } finally {
    await fs.rm(temporaryFile, { force: true });
  }
}

export async function archiveCliThread(threadId, archived = true) {
  const operation = archiveWrite.then(async () => {
    const archiveSet = await readArchiveSet();
    if (archiveSet.has(threadId) !== archived) {
      if (archived) archiveSet.add(threadId);
      else archiveSet.delete(threadId);
      await writeArchiveSet(archiveSet);
    }
    if (!archived) sessionInventoryVersion++;
    return { archived, threadId };
  });
  archiveWrite = operation.catch(() => {});
  return operation;
}

async function latestUsage(file, size) {
  const handle = await fs.open(file, "r");
  try {
    const tail = Buffer.allocUnsafe(Math.min(size, 128 * 1024));
    const { bytesRead } = await handle.read(tail, 0, tail.length, size - tail.length);
    for (const line of tail.toString("utf8", 0, bytesRead).split("\n").reverse()) {
      if (!line.includes('"token_count"')) continue;
      const record = safeJson(line);
      if (record?.type === "event_msg" && record.payload?.type === "token_count" && record.payload.info) {
        return usageFromPayload(record.payload, timestampSeconds(record.timestamp));
      }
    }
  } finally { await handle.close(); }
}

function indexedRelationship(row) {
  return threadRelationship({ ...row, source: safeJson(row.source) || row.source });
}

// A paginated fork stores only the new suffix. Its history_base can name
// an older segment than forked_from_id when editing an inherited turn.
// Never use metadata as a file path or import a subagent's copied context.
const headers = new Map();
function forkHeader(file, record) {
  const p = record?.payload;
  if (isContinuationPath(file) && ["event_msg", "response_item", "turn_context", "compacted"].includes(record?.type)) return {};
  return record?.type === "session_meta" && (p?.id === threadIdFromPath(file) || p?.id === segmentId(file))
    && !isInternalThread(p) && !p.attached_to_thread_id && !threadRelationship(p).isSubagent && !p.subagent_history_start_ordinal
    ? { source: p.forked_from_id, ordinal: p.forked_from_ordinal_exclusive, base: p.history_base } : null;
}

const fileRevision = s => [s.dev, s.ino, s.size, s.mtimeMs, s.ctimeMs].join(":");
async function sessionHeader(file, stat) {
  const key = fileRevision(stat);
  const parsed = (detailCaches.get(file) ?? threadSummaryCache.get(file))?.files[0];
  if (parsed && fileRevision(parsed) === key) return parsed.header;
  const cached = headers.get(file);
  if (cached?.key === key) return cached.value;
  const handle = await fs.open(file, "r");
  try {
    const chunks = [];
    let length = 0;
    for await (const chunk of sessionChunks(handle, file.endsWith(".zst"), 0, stat.size, 32 * 1024)) {
      const end = chunk.indexOf(10);
      chunks.push(Buffer.from(end < 0 ? chunk : chunk.subarray(0, end)));
      length += chunks.at(-1).length;
      if (length > 4 * 1024 * 1024) return null;
      if (end >= 0) break;
    }
    const value = forkHeader(file, safeJson(Buffer.concat(chunks).toString("utf8")));
    headers.set(file, { key, value });
    if (headers.size > 256) headers.delete(headers.keys().next().value);
    return value;
  } finally { await handle.close(); }
}

const sourceID = new RegExp(`^${UUID_RE}$`, "i");
const prefixCache = new Map();

export function clearForkHistory() {
  headers.clear();
  prefixCache.clear();
}

async function forkSegments(file, { bySegment, byId }, index) {
  if (!file) return {};
  let header = await sessionHeader(file, await fs.stat(file));
  const forkedFromId = header?.source;
  if (typeof forkedFromId !== "string" || !sourceID.test(forkedFromId)
      || forkedFromId === threadIdFromPath(file)) return {};

  // Walk *direct* parents first. A re-edit can point into a grandparent,
  // but it may only shorten the history the immediate parent inherited.
  const chain = [];
  const seen = new Set([threadIdFromPath(file)]);
  while (header.base) {
    const source = header.source;
    const root = bySegment.get(source);
    const { thread_id: target, end_ordinal_exclusive: endOrdinal, end_byte_offset: endByte } = header.base;
    if (!root || isContinuationPath(root) || seen.has(source) || !bySegment.get(target)
        || !Number.isSafeInteger(endOrdinal) || endOrdinal <= 0
        || !Number.isSafeInteger(endByte) || endByte <= 0
        || (header.ordinal != null && header.ordinal !== endOrdinal)) return {};
    seen.add(source);
    const row = index?.threads.get(source) ?? indexedSessions(source, [source])?.threads.get(source);
    if (row && (isInternalThread(row) || indexedRelationship(row).isSubagent)) return {};
    const stat = await fs.stat(root);
    header = await sessionHeader(root, stat);
    if (!header) return {};
    chain.push({ source, target, endOrdinal, endByte, root, stat });
  }

  const segments = [];
  for (const { source, target, endOrdinal, endByte, root, stat } of chain.reverse()) {
    if (threadIdFromPath(bySegment.get(target)) === source) {
      const files = [...byId.get(source)].sort(segmentOrder);
      for (const path of files) {
        const id = segmentId(path);
        if (bySegment.get(id) !== path) return {};
        const info = path === root ? stat : await fs.stat(path);
        const size = path.endsWith(".zst") ? null : info.size;
        segments.push({ id, source, files, file: path, size, stat: info });
        if (id === target) break;
      }
    } else {
      const position = segments.findIndex(segment => segment.id === target);
      if (position < 0) return {};
      segments.length = position + 1;
    }
    const last = segments.at(-1);
    if (last.id !== target || last.size !== null && endByte > last.size
        || last.endOrdinal != null && (endOrdinal > last.endOrdinal || endByte > last.endByte
          || (endOrdinal === last.endOrdinal) !== (endByte === last.endByte))
        || endOrdinal <= (segments.at(-2)?.endOrdinal ?? 0)) return {};
    Object.assign(last, { endOrdinal, endByte });
  }
  return { forkedFromId, segments, sources: chain.map(entry => entry.source),
    base: segments.map(s => [s.id, s.endOrdinal, s.endByte]) };
}

async function parseForkPrefix(segments, hiddenIDs) {
  const turns = [];
  let state, ordinal = 0, offset = 0, previousID;
  for (const segment of segments) {
    const { file, id, source, stat, endByte, endOrdinal } = segment;
    if (state?.id !== source) {
      if (state?.turns.at(-1)?.status === "inProgress") return [];
      state = sessionState(source, 0);
    }
    const parsed = await parseSessionFile(state, file, stat, null, true, endByte);
    if (!parsed.header || isInternalThread(state) || state.isSubagent) return [];
    const previous = parsed.header.base;
    if (previous && (previous.thread_id !== previousID ||
        previous.end_ordinal_exclusive !== ordinal || previous.end_byte_offset !== offset)) return [];
    ordinal += parsed.ordinal;
    offset = parsed.offset;
    previousID = id;
    if (offset !== parsed.position || endByte != null && (offset !== endByte || ordinal !== endOrdinal)) return [];
    if (endByte != null) {
      if (state.turns.at(-1)?.status === "inProgress") return [];
      const visible = await visibleForkTurns(segment, state.turns, hiddenIDs);
      if (!visible) return [];
      turns.push(...visible);
    }
  }
  return turns;
}

async function readForkPrefix(segments) {
  if (!segments.length) return {};
  // The filtered prefix also depends on restrictions written to continuations
  // after the cut. Include their paths and revisions even when the cut is fixed.
  const revisions = segments.map(s => [s.file, fileRevision(s.stat), s.endOrdinal, s.endByte]);
  for (const { file, files, endByte } of segments) {
    if (endByte == null || file === files.at(-1)) continue;
    for (const tail of files.slice(files.indexOf(file) + 1)) revisions.push([tail, fileRevision(await fs.stat(tail))]);
  }
  const key = JSON.stringify(revisions);
  const cached = prefixCache.get(key);
  if (cached) return cached;
  const hiddenIDs = [];
  const turns = await parseForkPrefix(segments, hiddenIDs);
  if (!turns.length) return {};
  const bytes = historyBytes(turns) + historyBytes(hiddenIDs);
  const entry = { turns, hiddenIDs, bytes };
  if (bytes <= 16 * 1024 * 1024) {
    prefixCache.set(key, entry);
    let total = [...prefixCache.values()].reduce((sum, entry) => sum + entry.bytes, 0);
    while (prefixCache.size > 4 || total > 16 * 1024 * 1024) {
      const oldest = prefixCache.keys().next().value;
      total -= prefixCache.get(oldest).bytes;
      prefixCache.delete(oldest);
    }
  }
  return entry;
}

async function visibleForkTurns(segment, turns, hiddenIDs) {
  // Late display restrictions apply to inherited items, even though
  // ordinary edits and tool output must stop at the original fork point.
  if (segment.endByte === segment.size && segment.file === segment.files.at(-1)) return turns;
  const hasImages = turns.some(t => t.items.some(item => item.type === "imageArtifact"));
  if (!hasImages && !turns.some(t => t.items.some(item => item.type === "agentMessage"))) return turns;
  // Summaries skip entire tool outputs, including trailing moderation.
  await readRollout(segment.files, { includeTurns: hasImages });
  const state = (hasImages ? detailCaches : threadSummaryCache).get(segment.files[0])?.state;
  if (!state || state.isSubagent || isInternalThread(state)) return null;
  return turns.map(turn => {
    const source = state.turnMap.get(turn.id);
    const replies = hiddenReplies.get(source), images = hiddenImages.get(source);
    if (!replies && !images) return turn;
    return { ...turn, items: turn.items.filter(item => {
      if (item.type === "agentMessage") {
        if (!replies?.has(item.id) && !replies?.has(replyFingerprint(item.text))) return true;
      } else if (item.type !== "imageArtifact" || !images?.has(item.id)) return true;
      hiddenIDs.push([turn.id, item.id]);
      return false;
    }) };
  });
}

async function readProjectedThread(files, index, names, options, fork) {
  if (!index) return null;
  const id = threadIdFromPath(files[0]);
  const row = index.threads.get(id);
  if (!row) return null;
  files.sort(segmentOrder);
  if (!files.some(file => file === row.rollout_path || file.replace(/\.zst$/, "") === row.rollout_path)) return null;
  const segments = await Promise.all(files.map(async file => {
    const key = segmentId(file);
    const projected = index.latest.get(key);
    if (!projected) return null;
    const stat = await fs.stat(file);
    const size = file.endsWith(".zst") ? null : stat.size;
    if (size !== null && projected.next_rollout_byte_offset !== size) return null;
    return { id: key, size, projected, stat };
  }));
  if (segments.some(segment => !segment)) return null;
  const last = segments.at(-1);
  const latest = last.projected;
  if (!latest.status) return null;
  const updatedAt = Math.max((row.updated_at_ms || 0) / 1000, latest.completed_at || latest.started_at || 0,
    last.size !== null ? last.stat.mtimeMs / 1000 : 0);
  const status = statusFromTurns([latest], updatedAt);
  const { isSubagent, ...relationship } = indexedRelationship(row);
  const thread = {
    id, sessionId: row.session_id || id, ...relationship, historyMode: row.history_mode, modelProvider: row.model_provider,
    model: row.model, reasoningEffort: row.reasoning_effort, cliVersion: row.cli_version,
    name: row.name || names?.get(id) || null, preview: row.preview || relationship.agentNickname || "未命名对话",
    createdAt: row.created_at_ms / 1000, updatedAt, recencyAt: row.recency_at_ms / 1000 || updatedAt,
    isPinned: Boolean(row.is_pinned), cwd: row.cwd || "未指定项目目录", path: files.at(-1), status,
    syncRevision: segments.map(({ stat, projected }) => [stat.ino, stat.mtimeMs, stat.size, projected.items_revision].join(":")).join("|"),
    canAcceptDirectInput: !isSubagent, _statusFromHistory: true,
    usage: row.tokens_used > 0 ? { total: { totalTokens: row.tokens_used } } : null,
    ...(isSubagent ? { agentStatus: latest.status === "inProgress"
      ? status.type === "active" ? "active" : "unknown" : agentStatus(latest.status),
      _agentStatusUpdatedAt: lifecycleTime(latest.completed_at || latest.started_at, row.updated_at_ms / 1000 || updatedAt) } : {}),
  };
  if (!options.includeTurns) return { thread, turns: [] };
  // A continuation may finish an open turn in its previous segment. Use
  // the streaming parser unless every inherited boundary is independent.
  if (fork.segments?.some(segment => segment.endByte == null || segment.file !== segment.files.at(-1))) return null;
  const page = indexedTurns(fork.segments?.length ? [...fork.segments, ...segments] : segments, options, nativeItem);
  if (!page) return null;
  if (!options.messagesOnly && last.size) thread.usage = await latestUsage(thread.path, last.size).catch(() => null) || thread.usage;
  return { thread, ...page };
}

async function readSessionGroup(files, index, names, options, inventory) {
  const row = index?.threads.get(threadIdFromPath(files[0]));
  if (row && isInternalThread(row)) return null;
  const relation = row && indexedRelationship(row);
  const fork = options.includeTurns && !relation?.isSubagent && inventory
    ? await forkSegments(files.find(file => !isContinuationPath(file)), inventory, index).catch(() => ({})) : {};
  const projected = await readProjectedThread(files, index, names, options, fork);
  if (projected) {
    if (fork.forkedFromId) {
      projected.thread.forkedFromId = fork.forkedFromId;
      projected.inheritedSources = fork.sources;
      projected.historyBase = fork.base;
    }
    return projected;
  }
  // The item projection may lag while state_5 still knows the spawn source
  // or parent edge. Apply it to the result, never to the cached JSONL state.
  const indexedChild = relation?.isSubagent ? { ...relation, sessionId: row.session_id } : undefined;
  const detail = await readCliThread(files, { ...options, indexedChild, names });
  if (isInternalThread(detail.thread)) return null;
  if (fork.forkedFromId && detail.thread.canAcceptDirectInput) {
    const { turns: prefix = [], hiddenIDs = [] } = await readForkPrefix(fork.segments).catch(() => ({}));
    const turns = [...prefix, ...detail.turns];
    if (new Set(turns.map(turn => turn.id)).size === turns.length) {
      return { ...detail, thread: { ...detail.thread, forkedFromId: fork.forkedFromId, turns }, turns, inheritedSources: fork.sources,
        historyBase: prefix.length ? [...fork.base, ...hiddenIDs] : [] };
    }
  }
  return detail;
}

function isNativeArchive(group, index, id) {
  const inArchive = file => {
    const relative = path.relative(ARCHIVED_SESSION_DIR, file);
    return relative && !relative.startsWith("..") && !path.isAbsolute(relative);
  };
  // An archived segment alone cannot hide an active continuation.
  return group.every(inArchive) || group.some(inArchive) && index?.threads.get(id)?.archived;
}

export async function listCliThreads({ archived = false, fresh = false, includeSubagents = config.includeSubagents, includeArchivedSubagents = false } = {}) {
  if (archived || fresh) {
    // A new child or native restore can precede the matching file watch event.
    await sessionScan;
    sessionInventoryVersion++;
  }
  const archiveSet = await readArchiveSet();
  const nativeArchives = new Set();
  const files = await findSessionFiles();
  const groups = Map.groupBy(files, threadIdFromPath);
  const index = indexedSessions();
  for (const [id, group] of groups) {
    if (isNativeArchive(group, index, id)) {
      archiveSet.add(id);
      nativeArchives.add(id);
    }
  }
  const presentFiles = new Set(files);
  for (const key of threadSummaryCache.keys()) if (!presentFiles.has(key)) threadSummaryCache.delete(key);
  const groupedFiles = [...groups.entries()]
    .filter(([id]) => archived === null || includeArchivedSubagents || (archived ? archiveSet.has(id) : !archiveSet.has(id)))
    .map(([, group]) => group);
  const settled = [];
  // Bound concurrent buffers when histories contain large inline images.
  let next = 0;
  await Promise.all(Array.from({ length: Math.min(4, groupedFiles.length) }, async () => {
    while (next < groupedFiles.length) {
      const group = groupedFiles[next++];
      try {
        const result = await readSessionGroup(group, index, null, { includeTurns: false });
        if (result) settled.push(result.thread);
      } catch { /* A file may have rotated between the directory scan and stat. */ }
    }
  }));
  // Read one title snapshot after scanning. A rename arriving mid-scan
  // applies to the entire list, without an index stat per rollout.
  const names = await readSessionIndexNames();
  const visible = settled.flatMap(thread => {
    const row = index?.threads.get(thread.id);
    const name = row?.name || names.get(thread.id) || thread.name;
    if (row && !row.thread_source && thread.canAcceptDirectInput && !name && thread.preview === "未命名对话"
        && thread.status.type !== "active") return [];
    return [name === thread.name ? thread : { ...thread, name }];
  })
    .filter((thread) => includeSubagents || !threadRelationship(thread).isSubagent)
    .filter((thread) => archived === null || includeArchivedSubagents && threadRelationship(thread).isSubagent || (archived ? archiveSet.has(thread.id) : !archiveSet.has(thread.id)))
    .sort((a, b) => (b.updatedAt || 0) - (a.updatedAt || 0));
  if (index && includeSubagents) addIndexedAgentStates(visible, id => groups.get(id).map(segmentId));
  if (archived) {
    for (const thread of visible) if (thread.canAcceptDirectInput !== false && !threadRelationship(thread).isSubagent) {
      thread.archiveScope = nativeArchives.has(thread.id) ? "codex" : "cloudex";
    }
  }
  return visible;
}

export function watchCliSessions(onChange, {
  getObservedThreadIds = () => [...detailCaches.keys()].map(threadIdFromPath),
  onMetadataChange,
} = {}) {
  const watchers = new Map();
  const observations = new Map();
  const sessionDir = path.resolve(config.codexSessionsDir);
  let stopped = false;
  let inventoryTimer;
  const changed = (event, candidate) => {
    if (!candidate || event === "rename" || !sessionFileSnapshot?.files.has(candidate)) {
      sessionInventoryVersion += 1;
      // macOS may coalesce a newly created directory and its first rollout
      // into a single directory event. Reconcile once after the burst.
      if (!inventoryTimer && !threadIdFromPath(candidate || "") && sessionFileSnapshot) {
        const previous = sessionFileSnapshot.files;
        inventoryTimer = setTimeout(async () => {
          inventoryTimer = null;
          const files = await findSessionFiles().catch(() => []);
          if (!stopped) for (const file of files) if (!previous.has(file)) onChange(file);
        }, 50);
        inventoryTimer.unref();
      }
    }
    onChange(candidate);
  };
  function attach(directory, recursive, listener) {
    try {
      const watcher = watch(directory, { recursive, persistent: false }, (event, filename) => {
        listener(event, filename ? path.join(directory, String(filename)) : null);
      });
      watchers.set(watcher, recursive && directory === sessionDir);
      if (watchers.get(watcher)) sessionWatchCount += 1;
      watcher.on("error", () => { close(watcher); changed("rename", null); });
      return watcher;
    } catch { return null; }
  }
  function close(watcher) {
    if (!watchers.has(watcher)) return;
    if (watchers.get(watcher)) sessionWatchCount -= 1;
    watchers.delete(watcher);
    watcher.close();
  }
  // A native notification and the fallback poll often see the same append.
  // Take the signature *before* publishing. Sampling afterwards could mark
  // the next, silent write as already delivered.
  const signature = stat => stat ? `${stat.dev}:${stat.ino}:${stat.ctimeMs}:${stat.mtimeMs}:${stat.size}` : "missing";
  async function sample(candidate, state, native = false) {
    if (state.reading) {
      if (native) state.again = true;
      return;
    }
    state.reading = true;
    const stat = await fs.stat(candidate).catch(() => null);
    state.reading = false;
    if (stopped) return;
    const previous = state.signature;
    state.signature = signature(stat);
    if ((native && (!state.notified || !stat)) || (previous !== undefined && previous !== state.signature)) {
      state.notified = true;
      changed(!stat || stat.isDirectory() ? "rename" : "change", candidate);
    }
    // A signal received during stat can refer to a later version. Recheck
    // without waiting for the next poll or blocking other paths.
    if (state.again) {
      state.again = false;
      void sample(candidate, state, true);
    }
  }
  function sessionChanged(event, candidate) {
    const state = observations.get(candidate);
    if (!state || !threadIdFromPath(candidate)) return changed(event, candidate);
    // A macOS append may be reported as a rename. Invalidate discovery
    // immediately as for a rotation, but publish the sampled version once.
    if (event === "rename") sessionInventoryVersion += 1;
    void sample(candidate, state, true);
  }
  let sessionWatcher;
  let archiveSessionWatcher;
  function attachSessions() {
    if (sessionWatcher) close(sessionWatcher);
    if (archiveSessionWatcher) close(archiveSessionWatcher);
    if (!stopped) sessionWatcher = attach(sessionDir, true, sessionChanged);
    if (!stopped) archiveSessionWatcher = attach(ARCHIVED_SESSION_DIR, true, sessionChanged);
  }
  sessionInventoryVersion += 1;
  attachSessions();
  const directories = new Set([path.dirname(sessionDir), path.dirname(ARCHIVED_SESSION_DIR), path.dirname(SESSION_INDEX_FILE), path.dirname(ARCHIVE_FILE)]);
  for (const directory of directories) {
    const listener = (event, candidate) => {
      if (!candidate || candidate === sessionDir || candidate === ARCHIVED_SESSION_DIR) {
        attachSessions();
        changed(event, candidate);
      } else if (candidate === SESSION_INDEX_FILE || candidate === ARCHIVE_FILE) onChange(candidate);
      else if (path.dirname(candidate) === config.codexHome && /^state_\d+\.sqlite(?:-wal)?$/.test(path.basename(candidate))) {
        onMetadataChange?.();
      }
    };
    let parent = directory;
    // A missing sessions/state directory can appear after startup. Watching the
    // nearest existing ancestor observes its creation as well as its contents.
    while (!attach(parent, parent !== directory, listener) && path.dirname(parent) !== parent) parent = path.dirname(parent);
  }
  let pollInFlight = false;
  async function pollObservedFiles() {
    if (stopped || pollInFlight) return;
    pollInFlight = true;
    try {
      const observed = [...new Set(getObservedThreadIds())];
      const known = new Map();
      const candidates = new Set([SESSION_INDEX_FILE, ARCHIVE_FILE]);
      for (const id of observed) {
        const files = [...(sessionFileSnapshot?.byId.get(id) || [])].sort(segmentOrder);
        const cached = detailCaches.get(files[0]) || threadSummaryCache.get(files[0]);
        for (const file of files) { candidates.add(file); candidates.add(path.dirname(file)); }
        for (const file of cached?.files || []) known.set(file.filePath, signature(file));
      }
      candidates.add(sessionDir);
      candidates.add(ARCHIVED_SESSION_DIR);
      const now = new Date();
      for (const date of [
        [now.getUTCFullYear(), now.getUTCMonth() + 1, now.getUTCDate()],
        [now.getFullYear(), now.getMonth() + 1, now.getDate()],
      ]) {
        let directory = sessionDir;
        for (const part of date) {
          directory = path.join(directory, String(part).padStart(2, "0"));
          candidates.add(directory);
        }
      }
      for (const file of observations.keys()) if (!candidates.has(file)) observations.delete(file);
      await Promise.all([...candidates].map(candidate => {
        if (!observations.has(candidate)) observations.set(candidate, { signature: known.get(candidate) });
        return sample(candidate, observations.get(candidate));
      }));
    } finally { pollInFlight = false; }
  }
  // Recursive fs.watch can silently stall on existing macOS session trees.
  // Stat only observed rollouts and the few directories that can gain a new
  // thread or continuation; the regular server poll reconciles the full list.
  const pollTimer = setInterval(() => { void pollObservedFiles().catch(() => {}); }, 250);
  pollTimer.unref();
  void pollObservedFiles().catch(() => {});
  return () => {
    stopped = true;
    clearInterval(pollTimer);
    clearTimeout(inventoryTimer);
    for (const watcher of [...watchers.keys()]) close(watcher);
  };
}

// SSE can reconnect from a disk snapshot before the first detail request.
// Read only the lineage headers, never the entire chat, on that path.
export async function cliForkSources(threadId) {
  if (!sourceID.test(threadId)) return [];
  await findSessionFiles();
  const inventory = sessionFileSnapshot;
  const file = inventory.bySegment.get(threadId);
  if (!file || isContinuationPath(file)) return null;
  const header = await sessionHeader(file, await fs.stat(file));
  if (!header?.source) return [];
  const fork = await forkSegments(file, inventory);
  return fork.sources ?? null;
}

export async function cliMessageReader(filterTurns) {
  const byId = Map.groupBy(await findSessionFiles(), threadIdFromPath);
  const inventory = sessionFileSnapshot;
  const index = indexedSessions();
  return async id => {
    const files = byId.get(id);
    if (!files) return [];
    const detail = await readSessionGroup(files, index, null, { includeTurns: true, messagesOnly: true }, inventory);
    return filterTurns && detail ? filterTurns(id, detail.turns, detail.inheritedSources) : detail?.turns || [];
  };
}

export async function readCliThreadById(threadId, options = {}) {
  const files = await findSessionFiles();
  const matches = files.filter((candidate) => threadIdFromPath(candidate) === threadId);
  if (matches.length === 0) {
    const error = new Error("CLI session not found");
    error.status = 404;
    throw error;
  }
  const index = indexedSessions(threadId, matches.map(segmentId));
  if (options.requireUnarchived && (isNativeArchive(matches, index, threadId) || (await readArchiveSet()).has(threadId))) {
    throw Object.assign(new Error("请先恢复已归档的会话，再继续队列"), { status: 409 });
  }
  const inventory = sessionFileSnapshot;
  const result = await readSessionGroup(matches, index, await readSessionIndexNames(), { includeTurns: true, ...options }, inventory);
  if (!result) throw Object.assign(new Error("Internal Codex thread"), { status: 403 });
  return result;
}
