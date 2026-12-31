import crypto from "node:crypto";
import { redactCommand } from "./codex-items.js";

const commandRequest = "item/commandExecution/requestApproval";
const permissionRequest = "item/permissions/requestApproval";
const labels = {
  network: "访问网络", offline: "禁止网络访问", read: "读取", write: "写入",
  deny: "禁止访问", depth: "最大扫描深度", unknown: "无法完整显示请求的权限",
};

function knownFields(value, fields) {
  return value && typeof value === "object" && !Array.isArray(value)
    && Object.keys(value).every(key => fields.includes(key));
}

function displayPath(value) {
  if (typeof value === "string") return value;
  if (value?.type === "path" && knownFields(value, ["type", "path"])) return value.path;
  if (value?.type === "glob_pattern" && knownFields(value, ["type", "pattern"]) && typeof value.pattern === "string"
      && value.pattern.trim()) return "[glob] " + value.pattern;
  if (value?.type !== "special" || !knownFields(value, ["type", "value"])) return;
  const special = value.value;
  if (!knownFields(special, ["kind", "subpath"])
      || !["root", "minimal", "project_roots", "tmpdir", "slash_tmp"].includes(special.kind)) return;
  if (special.subpath != null && (special.kind !== "project_roots" || typeof special.subpath !== "string")) return;
  return "[" + special.kind + "]" + (special.subpath ? "/" + special.subpath : "");
}

// Keep the exact profile for the upstream reply. Project both generations of
// file rules for display and never invite a grant for an unrecognized scope.
function permissionDetails(profile) {
  if (profile == null) return [];
  const details = [];
  const unknown = [{ access: "unknown" }];
  if (!knownFields(profile, ["network", "fileSystem"])) return unknown;
  const { network, fileSystem: files } = profile;
  if (network != null && !knownFields(network, ["enabled"])) return unknown;
  if (network?.enabled != null) {
    if (typeof network.enabled !== "boolean") return unknown;
    details.push({ access: network.enabled ? "network" : "offline" });
  }
  if (files == null) return details;
  if (!knownFields(files, ["read", "write", "entries", "globScanMaxDepth"])) return unknown;
  const groups = { read: new Set(), write: new Set(), deny: new Set() };
  for (const access of ["read", "write", "entries"]) {
    if (files[access] == null) continue;
    if (!Array.isArray(files[access])) return unknown;
    for (const rule of files[access]) {
      const entry = access === "entries" ? rule : { access, path: rule };
      if (!knownFields(entry, ["access", "path"]) || typeof entry.access !== "string"
          || !Object.hasOwn(groups, entry.access)) return unknown;
      const target = displayPath(entry.path);
      if (typeof target !== "string" || !target.trim() || /[\x00-\x1F\x7F\u202A-\u202E\u2066-\u2069]/.test(target)) return unknown;
      groups[entry.access].add(target);
    }
  }
  for (const [access, targets] of Object.entries(groups)) {
    if (targets.size) details.push({ access, targets: [...targets] });
  }
  if (files.globScanMaxDepth != null) {
    if (!Number.isSafeInteger(files.globScanMaxDepth) || files.globScanMaxDepth < 1) return unknown;
    details.push({ access: "depth", targets: [String(files.globScanMaxDepth)] });
  }
  return details;
}

export function approvalFromRequest({ id, method, params = {} }) {
  if (![commandRequest, permissionRequest, "item/fileChange/requestApproval"].includes(method)) return null;
  const kind = method === commandRequest ? (params.kind == null ? "command" : String(params.kind)) : null;
  const command = Array.isArray(params.command) ? params.command.join(" ") : params.command;
  const redacted = command && redactCommand(command);
  const details = params.permissions != null && params.additionalPermissions != null
    ? [{ access: "unknown" }] : permissionDetails(params.permissions ?? params.additionalPermissions);
  const human = kind === "humanCommand";
  const defaults = human ? ["accept", "decline", "cancel"] : ["accept", "acceptForSession", "decline"];
  const canGrant = !details.some(detail => detail.access === "unknown")
    && (kind === null || ["command", "writeStdin", "humanCommand"].includes(kind))
    && (method !== permissionRequest || (params.permissions != null && details.length > 0));
  const choices = params.availableDecisions ?? defaults;
  const availableDecisions = Array.isArray(choices) ? [...new Set(choices.filter(choice => {
    if (choice === "cancel") return method !== permissionRequest;
    if (choice === "decline") return true;
    return canGrant && (choice === "accept" || (!human && choice === "acceptForSession"));
  }))] : [];
  const requestKey = crypto.randomUUID();
  return {
    id: String(id), method, kind, requestKey, receiptId: "approval-" + requestKey,
    threadId: params.threadId || null,
    turnId: params.turnId || null,
    itemId: params.itemId || null,
    reason: params.reason || null,
    command: command || null,
    ...(redacted && redacted !== command ? { redactedCommand: redacted } : {}),
    cwd: params.cwd || null,
    grantRoot: params.grantRoot || null,
    commandActions: params.commandActions || null,
    networkApprovalContext: params.networkApprovalContext || null,
    availableDecisions,
    permissionDetails: details,
    permissionSummary: details.map(({ access, targets }) =>
      targets ? labels[access] + "  " + targets.join("\n  ") : labels[access]).join("\n") || null,
    requestedAt: Date.now(),
  };
}
