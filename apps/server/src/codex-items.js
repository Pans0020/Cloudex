import path from "node:path";
import { mediaAttachments } from "./media-attachments.js";

export function redactCommand(command) {
  return String(command || "")
    .replace(/(Authorization:\s*(?:Bearer|Basic)\s+)[^'"\s]+/gi, "$1[REDACTED]")
    .replace(/\b(OPENAI_API_KEY|AUTH_TOKEN|CODEX_API_KEY|GITHUB_TOKEN|GH_TOKEN)=(?!\$\()(?:"(?:\\.|[^"\\])*"|'[^']*'|[^\s"';&|]+)/gi, "$1=[REDACTED]");
}

export function commandActivity(command) {
  const value = String(command || "").trim();
  const mutating = /(^|[;&|]\s*)(npm|npx|node|xcodebuild|make|kill|mv|cp|rm|mkdir|touch|chmod|git\s+(add|commit|push|pull|checkout|switch|restore|reset)|curl\b[^\n]*(--request|-X)\s*(POST|PUT|PATCH|DELETE))\b/i;
  if (mutating.test(value)) return "ran";
  const explored = /(^|[;&|]\s*|\b)(rg|grep|find|fd|ls|pwd|head|tail|cat|wc|stat|which|ps\s+aux|sed\s+-n|git\s+(status|diff|log|show)|command\s+-v)\b/i;
  return explored.test(value) ? "explored" : "ran";
}

export function editedFilesFromSections(sections) {
  if (sections.length === 0) return "files";
  return sections.map((section) => {
    const title = `${section.name} +${section.additions} -${section.deletions}`;
    if (section.snippets.length === 0) return title;
    return `${title}\n${section.snippets.join("\n")}`;
  }).join("\n");
}

export function editedPatchSections(patch) {
  const sections = [];
  let current = null;
  for (const line of String(patch || "").split(/\r?\n/)) {
    const header = line.match(/^\*\*\* (?:Update|Add|Delete) File:\s*(.+)$/);
    if (header) {
    current = { name: path.basename(header[1].trim()), lines: [] };
    sections.push(current);
    continue;
  }
    if (!current || line.startsWith("*** ")) continue;
    if (line.startsWith("*** Move to:")) continue;
    current.lines.push(line);
  }
  return sections.map((section) => ({
    name: section.name,
    additions: section.lines.filter((line) => line.trimStart().startsWith("+")).length,
    deletions: section.lines.filter((line) => line.trimStart().startsWith("-")).length,
    snippets: patchSnippets(section.lines),
    lines: patchDiffLines(section.lines),
  })).filter((section) => section.name);
}

function patchSnippets(lines) {
  const changedIndexes = lines
    .map((line, index) => (/^[+-]/.test(line) ? index : -1))
    .filter((index) => index >= 0);
  const snippets = [];
  let cursor = 0;
  while (cursor < changedIndexes.length && snippets.length < 10) {
    const start = changedIndexes[cursor];
    let end = start;
    cursor += 1;
    while (cursor < changedIndexes.length && changedIndexes[cursor] <= end + 1) {
      end = changedIndexes[cursor];
      cursor += 1;
    }
    const from = Math.max(0, start - 1);
    const to = Math.min(lines.length - 1, end + 1);
    for (let index = from; index <= to; index += 1) {
      const rendered = renderPatchLine(lines[index]);
      const text = stringifyPatchLine(rendered);
      if (text && !snippets.includes(text)) snippets.push(text);
    }
  }
  return snippets;
}

function patchDiffLines(lines) {
  const result = [];
  let oldLineNumber = 1;
  let newLineNumber = 1;
  for (const rawLine of lines) {
    if (rawLine.startsWith("@@")) {
      result.push({ kind: "header", text: rawLine.trim(), lineNumber: null });
      const range = rawLine.match(/^@@\s+-(\d+)(?:,\d+)?\s+\+(\d+)(?:,\d+)?\s+@@/);
      if (range) {
        oldLineNumber = Number(range[1]);
        newLineNumber = Number(range[2]);
      }
      continue;
    }
    const parsed = renderPatchLine(rawLine);
    if (!parsed) continue;
    const kind = parsed.kind;
    if (kind === "context") {
      result.push({ kind, text: parsed.text, lineNumber: newLineNumber });
      oldLineNumber += 1;
      newLineNumber += 1;
    } else if (kind === "addition") {
      result.push({ kind, text: parsed.text, lineNumber: newLineNumber });
      newLineNumber += 1;
    } else if (kind === "deletion") {
      result.push({ kind, text: parsed.text, lineNumber: oldLineNumber });
      oldLineNumber += 1;
    }
  }
  return result;
}

function stringifyPatchLine(line) {
  if (!line) return "";
  if (line.kind === "addition") return `  + ${line.text}`;
  if (line.kind === "deletion") return `  - ${line.text}`;
  if (line.kind === "context") return `    ${line.text}`;
  return line.text || "";
}

function renderPatchLine(line) {
  if (!line) return "";
  const prefix = line[0];
  const value = line.slice(1).trimEnd();
  if (prefix === "+") return { kind: "addition", text: value };
  if (prefix === "-") return { kind: "deletion", text: value };
  if (prefix === " ") return { kind: "context", text: value.trimEnd() };
  return { kind: "context", text: line.trimEnd() };
}

export function isHiddenAgentMessage(item) {
  const mode = item?.moderation?.display?.mode;
  return mode != null ? mode !== "show" : item?.moderation?.moderated === true;
}

// JSONL can contain both a tool invocation and its image result. Keep their
// IDs distinct across all transports, including already normalized replay.
export function imageArtifact(item, startedAtMs = item.startedAtMs) {
  const images = mediaAttachments(item);
  if (!images.length) return null;
  const id = typeof item.id === "string" && item.id && !item.id.endsWith("-images") ? `${item.id}-images` : item.id;
  return { type: "imageArtifact", id, createdAt: startedAtMs != null ? startedAtMs / 1000 : item.createdAt,
    attachments: images };
}

// The history projection, app-server pages and live notifications carry the
// same ThreadItem. Keep user-visible content without retaining raw tool output.
export function nativeItem(item, startedAtMs, completedAtMs) {
  if (!item || isHiddenAgentMessage(item)) return null;
  const { id, type, status, exitCode } = item;
  const createdAt = startedAtMs != null ? startedAtMs / 1000 : item.createdAt;
  const basic = { type, id, createdAt };
  const artifact = imageArtifact(item, startedAtMs);
  if (artifact) return artifact;
  if (Array.isArray(item.attachments)) {
    const attachments = item.attachments.filter(a => typeof a?.name === "string" && typeof a.kind === "string"
      && (a.path == null || typeof a.path === "string")).map(({ name, kind, path }) => ({ name, kind, path }));
    if (attachments.length) basic.attachments = attachments;
  }
  if (type === "userMessage") return { ...basic, clientId: item.clientId ?? item.client_id, content: item.content || [] };
  if (type === "agentMessage" || type === "plan") return { ...basic, text: item.text, phase: item.phase };
  if (type === "contextCompaction") return { ...basic, compressed: true };
  if (type === "reasoning") {
    const summary = Array.isArray(item.summary) && item.summary.filter(text => typeof text === "string" && text.trim());
    return summary?.length ? { ...basic, summary } : null;
  }
  const durationMs = item.durationMs ?? (startedAtMs != null && completedAtMs != null ? completedAtMs - startedAtMs : null);
  const duration = durationMs != null && durationMs >= 0 ? (durationMs < 1000 ? durationMs + " ms" : (durationMs / 1000).toFixed(1) + "s") : null;
  const operation = { ...basic, type: "commandExecution", activity: "ran", status, duration };
  if (type === "commandExecution") {
    const command = redactCommand(item.command).trim();
    return { ...operation, command, activity: item.activity || commandActivity(command), exitCode, diff: item.diff, duration: item.duration || duration };
  }
  if (type === "fileChange") {
    const diff = (item.changes || []).map(change => {
      const raw = String(change.diff || "").replace(/\n$/, "");
      const prefix = ({ add: "+", delete: "-" })[change.kind?.type] || "";
      const lines = raw ? raw.split(/\r?\n/).map(line => prefix + line) : [];
      return { name: path.basename(change.path || ""), additions: lines.filter(line => line.startsWith("+")).length,
        deletions: lines.filter(line => line.startsWith("-")).length, lines: patchDiffLines(lines) };
    });
    return { ...operation, activity: "edited", diff, command: diff.map(file => file.name).join(", ") };
  }
  if (type === "mcpToolCall") return { ...operation, command: [item.server, item.tool].filter(Boolean).join(".") };
  if (type === "dynamicToolCall" || type === "collabAgentToolCall") return { ...operation, command: item.tool || type };
  if (type === "webSearch") return { ...operation, command: item.query || "Web search", activity: "explored" };
  if (type === "sleep") return { ...operation, command: "sleep" };
  if (type === "imageGeneration") return { ...operation, command: "image generation" };
  return basic.attachments ? basic : null;
}
