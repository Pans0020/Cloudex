import os from "node:os";
import path from "node:path";
import crypto from "node:crypto";
import fs from "node:fs";

const codexHome = path.resolve(process.env.CODEX_HOME || path.join(os.homedir(), ".codex"));
const standaloneCodexBin = path.join(codexHome, "packages", "standalone", "current", "bin", "codex");
function executable(file) {
  if (!file) return null;
  try {
    fs.accessSync(file, fs.constants.X_OK);
    return fs.statSync(file).isFile() ? file : null;
  } catch {
    return null;
  }
}

function findCommand(name) {
  if (path.basename(name) !== name) return executable(name);
  const filename = process.platform === "win32" && !name.endsWith(".exe") ? name + ".exe" : name;
  for (const directory of (process.env.PATH || "").split(path.delimiter)) {
    if (!directory) continue;
    const found = executable(path.resolve(directory, filename));
    if (found) return found;
  }
  return null;
}

function bundledClaudeFromDesktop() {
  if (process.platform !== "darwin") return null;
  const root = path.join(os.homedir(), "Library", "Application Support", "Claude-3p", "claude-code");
  try {
    return fs.readdirSync(root, { withFileTypes: true })
      .filter((entry) => entry.isDirectory())
      .map((entry) => path.join(root, entry.name, "claude.app", "Contents", "MacOS", "claude"))
      .filter(executable)
      .sort((left, right) => fs.statSync(right).mtimeMs - fs.statSync(left).mtimeMs)[0] || null;
  } catch {
    return null;
  }
}
function windowsCodexBin() {
  if (process.platform !== "win32") return null;
  const root = path.join(os.homedir(), "AppData", "Local", "OpenAI", "Codex", "bin");
  try {
    return fs.readdirSync(root, { withFileTypes: true })
      .filter((entry) => entry.isDirectory())
      .map((entry) => path.join(root, entry.name, "codex.exe"))
      .filter(executable)
      .sort((left, right) => fs.statSync(right).mtimeMs - fs.statSync(left).mtimeMs)[0] || null;
  } catch {
    return null;
  }
}

const commands = {
  codex: process.env.CODEX_BIN ? findCommand(process.env.CODEX_BIN) : findCommand("codex")
    || executable(standaloneCodexBin)
    // A CLI on PATH takes precedence over Desktop's exported CLI.
    || executable(process.env.CODEX_CLI_PATH)
    || windowsCodexBin(),
  qwen: findCommand(process.env.QWEN_BIN || "qwen"),
  claude: process.env.CLAUDE_BIN ? findCommand(process.env.CLAUDE_BIN) : findCommand("claude") || bundledClaudeFromDesktop(),
};

// Prefer the largest available group. Its first entry is the default for older clients.
const providerGroups = {
  all: ["codex", "qwen", "claude"],
  both: ["codex", "qwen"],
  "codex-claude": ["codex", "claude"],
  "qwen-claude": ["qwen", "claude"],
  codex: ["codex"],
  qwen: ["qwen"],
  claude: ["claude"],
};
const agentProvider = process.env.CLOUDEX_AGENT_PROVIDER
  || Object.keys(providerGroups).find(mode => providerGroups[mode].every(name => commands[name]))
  || "codex";
if (!Object.hasOwn(providerGroups, agentProvider)) throw new Error(`Unknown CLOUDEX_AGENT_PROVIDER: ${agentProvider}`);

export function validateProviderCommands() {
  const labels = { codex: "Codex", qwen: "Qwen Code", claude: "Claude Code" };
  for (const name of config.providers) {
    if (commands[name]) continue;
    throw new Error(`找不到 ${labels[name]} CLI：${config[name + "Bin"]}。请先安装或通过 ${name.toUpperCase()}_BIN 指定可执行文件路径。`);
  }
}

const qwenModels = (process.env.QWEN_MODELS || "")
  .split(",")
  .map((value) => value.trim())
  .filter(Boolean);
const qwenHome = process.env.QWEN_HOME || path.join(os.homedir(), ".qwen");
const claudeHome = process.env.CLAUDE_HOME || path.join(os.homedir(), ".claude");

const host = process.env.HOST || "0.0.0.0";
const authToken = process.env.AUTH_TOKEN || "";
const fileRoots = (process.env.FILE_ROOTS || process.cwd())
  .split(path.delimiter)
  .map((item) => path.resolve(item))
  .filter(Boolean);

export const config = {
  agentProvider,
  providers: providerGroups[agentProvider],
  host,
  port: Number(process.env.PORT || 8890),
  authToken,
  codexHome,
  codexBin: commands.codex || process.env.CODEX_BIN || "codex",
  qwenBin: commands.qwen || process.env.QWEN_BIN || "qwen",
  claudeBin: commands.claude || process.env.CLAUDE_BIN || "claude",
  qwenSessionsDir: process.env.QWEN_SESSIONS_DIR
    || path.join(qwenHome, "projects"),
  qwenModels,
  qwenDefaultModel: process.env.QWEN_DEFAULT_MODEL || qwenModels[0] || null,
  claudeModels: (process.env.CLAUDE_MODELS || "").split(",").map((value) => value.trim()).filter(Boolean),
  claudeDefaultModel: process.env.CLAUDE_DEFAULT_MODEL || null,
  // Qwen Code is versioned independently from Cloudex. These keep its CLI
  // invocation configurable without baking a particular release into the API.
  qwenCommandArgs: process.env.QWEN_COMMAND_ARGS || "--output-format stream-json --prompt",
  qwenResumeArgs: process.env.QWEN_RESUME_ARGS || "-r {sessionId}",
  qwenApprovalMode: process.env.QWEN_APPROVAL_MODE || null,
  claudeSessionsDir: process.env.CLAUDE_SESSIONS_DIR || path.join(claudeHome, "projects"),
  claudeCommandArgs: process.env.CLAUDE_COMMAND_ARGS || "--print --output-format stream-json --verbose",
  claudeResumeArgs: process.env.CLAUDE_RESUME_ARGS || "--resume {sessionId}",
  codexConfigPath: process.env.CODEX_CONFIG_PATH
    || path.join(codexHome, "config.toml"),
  historySource: process.env.CLOUDEX_HISTORY_SOURCE || "cli-local",
  includeSubagents: process.env.CLOUDEX_INCLUDE_SUBAGENTS === "true",
  activeStaleSeconds: Number(process.env.CLOUDEX_ACTIVE_STALE_SECONDS || 4 * 60 * 60),
  codexSessionsDir: process.env.CODEX_SESSIONS_DIR
    || path.join(codexHome, "sessions"),
  stateDir: process.env.CLOUDEX_STATE_DIR || path.join(process.cwd(), ".cloudex-state"),
  controlSocketPath: process.env.CODEX_CONTROL_SOCKET
    || path.join(codexHome, "app-server-control", "app-server-control.sock"),
  fileRoots,
  defaultCwd: path.resolve(process.env.DEFAULT_CWD || process.cwd()),
  isLoopback: host === "127.0.0.1" || host === "localhost" || host === "::1",
  nodeVersion: process.version,
  machine: os.hostname(),
};

export function createDevToken() {
  return crypto.randomBytes(18).toString("base64url");
}
