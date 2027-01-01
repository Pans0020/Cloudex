// Isolated UI files, never starts Codex or indexes real sessions.
import http from "node:http";
import { hash } from "node:crypto";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { MessageQueue } from "../src/message-queue.js";
const root = await fs.mkdtemp(path.join(os.tmpdir(), "cloudex-preview-fixture-"));
process.env.HOST = "127.0.0.1"; process.env.FILE_ROOTS = root;
process.env.AUTH_TOKEN = "";
process.env.CLOUDEX_STATE_DIR = path.join(root, "state");
process.env.CODEX_HOME = path.join(root, "codex");
process.env.CODEX_BIN = path.join(root, "unused-cli");
process.env.CODEX_CONTROL_SOCKET = path.join(root, "unused.sock");
process.env.CODEX_SESSIONS_DIR = path.join(process.env.CODEX_HOME, "sessions");
process.env.CODEX_ARCHIVED_SESSIONS_DIR = path.join(process.env.CODEX_HOME, "archived_sessions");
process.env.CLOUDEX_AGENT_PROVIDER = "codex";
process.env.CLOUDEX_HISTORY_SOURCE = "cli-local";
// Use the production GET handler and SSE publisher with an isolated peer.
// This test process never starts a controller connection or calls a model.
const { config } = await import("../src/config.js");
const { CodexClient } = await import("../src/codex-client.js");
let remoteAccount;
async function switchAccount(name) {
  if (name === "off") {
    remoteAccount = undefined;
    config.historySource = "cli-local";
    readPeer?.emit("notification", { method: "account/updated", params: {} });
    await updateReadFixture("off");
    return;
  }
  if (!["east", "west"].includes(name)) return;
  if (!remoteAccount) await updateReadFixture("reset");
  config.historySource = "api-only";
  const east = name === "east";
  remoteAccount = {
    id: east ? "12000000-0000-4000-8000-000000000001" : "12000000-0000-4000-8000-000000000002",
    cwd: "/ui/City Atlas", source: "cli", status: { type: "idle" },
    name: east ? "查看东侧步道" : "查看西侧步道", updatedAt: 100,
  };
  readPeer.emit("notification", { method: "account/updated", params: {} });
}
let goalPeer, goal = null, goalReads = 0;
let readPeer, readState, readConflict, readWrites = 0, stateQueries = 0;
CodexClient.prototype.listModels = async function() {
  readPeer = this;
  this.socket = { closed: false };
  return { data: [] };
};
async function updateReadFixture(action) {
  if (action === "reset") {
    await handle({ method: "GET", headers: {} }, { writeHead() {}, end() {} }, new URL("http://localhost/api/models"));
    readConflict = false;
    readWrites = stateQueries = 0;
    readState = { revision: "one", firstUnread: { type: "turn", turnId: "release2" } };
  } else if (action === "off") {
    if (readPeer) readPeer.socket = null;
    readState = readPeer = null;
  } else if (action === "offline") {
    publishReceipt(readState.firstUnread);
  } else if (action === "conflict") {
    readConflict = true;
  } else if (action === "elsewhere") {
    publishReceipt(null);
  } else if (action === "new-reply") {
    publishReceipt({ type: "turn", turnId: "release2" });
  }
}
function publishReceipt(firstUnread) {
  readState = { revision: readState.revision + "-", firstUnread };
  readPeer.emit("notification", { method: "thread/readState/changed", params: { threadId: thread(5), readState } });
}
CodexClient.prototype.request = async function(method, params) {
  if (remoteAccount && method === "thread/list") {
    if (!params.currentAccountOnly || params.archived ||
        (params.includedThreadIds && !params.includedThreadIds.includes(remoteAccount.id))) return { data: [] };
    return { data: [remoteAccount], readStates: { [remoteAccount.id]: { revision: "seen", firstUnread: null } } };
  }
  if (remoteAccount && method === "thread/read") {
    if (params.threadId !== remoteAccount.id) throw Object.assign(new Error("Not visible"), { status: 403 });
    return { thread: { ...remoteAccount, turns: params.includeTurns ? [{ id: "walk", status: "completed", items: [
      { type: "userMessage", id: "ask", content: [{ type: "text", text: "步道可以通行吗？" }] },
      { type: "agentMessage", id: "answer", text: remoteAccount.name.slice(2) + "已开放。", phase: "final_answer" },
    ] }] : [] } };
  }
  if (readPeer && method === "thread/list" && params?.includedThreadIds?.includes(thread(5)) && params.currentAccountOnly) {
    stateQueries++;
    return { data: [{ id: thread(5), source: "cli", cwd: "/ui/City Atlas" }], readStates: { [thread(5)]: readState } };
  }
  if (readPeer && method === "thread/readState/update" && params.threadId === thread(5)) {
    readWrites++;
    if (readConflict) {
      readConflict = false;
      publishReceipt({ type: "turn", turnId: "release3" });
    }
    if (params.expectedRevision !== readState.revision) {
      throw Object.assign(new Error("read state changed"), { error: { code: -32600,
        data: { reason: "readStateConflict", readState } } });
    }
    publishReceipt(params.operation.type === "read" ? null : { type: "threadStart" });
    return { readState };
  }
  if (method === "thread/list" && params?.includedThreadIds?.[0] === thread(0) && params.currentAccountOnly) {
    return { data: [{ id: thread(0), source: "cli", cwd: "/ui/City Atlas" }] };
  }
  if (method === "thread/goal/get" && params?.threadId === thread(0)) {
    goalPeer = this;
    goalReads++;
    return { goal };
  }
  if (method === "thread/unsubscribe") return {};
  throw new Error("Not available on the preview peer");
};
// The production routes can only answer these synthetic requests through the test peer.
let checkpointTurn;
const decisions = [];
function checkpoint(action) {
  if (action === "off") {
    readPeer?.emit("notification", { method: "serverRequest/resolved", params: { requestId: 263 } });
    return;
  }
  if (!checkpointTurn || !readPeer) throw new Error("Missing review fixture");
  const first = action === "index";
  readPeer.emit("serverRequest", { id: 263, method: "item/commandExecution/requestApproval", params: {
    threadId: thread(9), turnId: checkpointTurn, itemId: first ? "index" : "clear",
    kind: "humanCommand", cwd: "/ui/City Atlas",
    reason: first ? "同步新的步道索引，保留已收藏的路线。" : "清理上一版地图缓存。",
    command: first ? "npm run maps:index" : "npm run maps:clean",
    additionalPermissions: { network: { enabled: first }, fileSystem: {
      write: [first ? "/ui/City Atlas/Index" : "/ui/City Atlas/Cache"],
    } },
  } });
}
const questionIDs = [261, 262];
let questionWrites = 0, correctAnswers = 0;
CodexClient.prototype.respondServerRequest = function(id, result) {
  if (id === 263) { decisions.push(result.decision); return; }
  if (!questionIDs.includes(id)) throw new Error("Unexpected fixture response");
  questionWrites++;
  const expected = id === 261 ? "West" : "仅无线局域网";
  if (result.answers?.route?.answers?.[0] === expected && Object.keys(result).length === 1) correctAnswers++;
};
function updateQuestion(action) {
  if (action === "off" || action === "reset") {
    for (const requestId of questionIDs) {
      readPeer?.emit("notification", { method: "serverRequest/resolved", params: { requestId } });
    }
    questionWrites = correctAnswers = 0;
    return;
  }
  const blocking = action === "required";
  const replace = action === "replace";
  const options = [
    { label: "仅无线局域网", description: "连接无线局域网后再继续下载。" },
    { label: "允许蜂窝网络", description: "断开无线局域网后也能继续，可能产生流量费用。" },
  ];
  readPeer.emit("serverRequest", { id: blocking ? 262 : 261, method: "item/tool/requestUserInput", params: {
    threadId: thread(blocking ? 4 : 1), turnId: "map", itemId: "route", isBlocking: blocking,
    questions: [{ id: "route", header: replace ? "地图区域" : "下载设置",
      question: replace ? "优先下载哪个区域？" : (blocking ? "校验时可以使用哪些网络？" : "什么时候自动恢复下载？"),
      options: replace ? null : options, isOther: !blocking, isSecret: false }],
  } });
}

function updateGoal(action) {
  if (action === "reset") {
    goalReads = 0;
    goalPeer = null;
    goal = { threadId: thread(0), objective: "网络中断时保留下载进度，重新联网后只补齐缺失的地图切片。",
      status: "active", timeUsedSeconds: 128, tokensUsed: 3016, tokenBudget: null, createdAt: 1, updatedAt: 2 };
  } else if (action === "pause" && goal) {
    goal = { ...goal, status: "paused", tokenBudget: 15000, tokensUsed: 7000, updatedAt: 3 };
    goalPeer?.emit("notification", { method: "thread/goal/updated", params: { threadId: thread(0), goal } });
  } else if (action === "clear") {
    goal = null;
    goalPeer?.emit("notification", { method: "thread/goal/cleared", params: { threadId: thread(0) } });
  }
}

const { handle, errorResponse, notifyHistoryChanged } = await import("../src/server.js");
const { watchCliSessions } = await import("../src/cli-sessions.js");
process.removeAllListeners("SIGTERM");
await fs.mkdir(process.env.CODEX_SESSIONS_DIR, { recursive: true });
const stopWatch = watchCliSessions(notifyHistoryChanged);

// The simulator reads these files through the production HTTP and SSE handlers.
// The control route accepts fixed transitions and no external paths or commands.
const thread = index => "10000000-0000-4000-8000-00000000000" + index;
const rollout = index => path.join(process.env.CODEX_SESSIONS_DIR, "rollout-2026-12-31-" + thread(index) + ".jsonl");
const row = (type, payload) => JSON.stringify({ timestamp: new Date().toISOString(), type, payload }) + "\n";
const event = (type, properties = {}, turn_id = "map") => row("event_msg", { type, turn_id, ...properties });
const answer = message => event("agent_message", { message, phase: "final_answer" });
const originalReply = moderation => event("item_completed", {
  item: { id: "map-answer", type: "AgentMessage", phase: "final_answer", text: "旧版路线需要检查。", moderation },
}, "inherited");
const routeReply = (id, text, moderation) => event("item_completed", {
  item: { id: "route-answer", type: "AgentMessage", phase: "final_answer", text, moderation },
}, id);

async function updateHistory(action) {
  if (action === "checkpoint") {
    decisions.length = 0;
    checkpointTurn = "check-" + Date.now();
    return fs.writeFile(rollout(9), row("session_meta", { id: thread(9), name: "更新步道索引", cwd: "/ui/City Atlas", source: "cli" }) +
      event("task_started", {}, checkpointTurn) +
      event("user_message", { message: "更新步道索引，原来的地图缓存先留着。" }, checkpointTurn) +
      event("agent_message", { message: "收藏的路线已备份，接下来会更新索引。", phase: "commentary" }, checkpointTurn));
  }
  if (action === "route-reuse") {
    const routes = [["north", "检查北线", "北线需要重新测量 north-loop"], ["south", "检查南线", "南线可以通行 south-loop"]];
    const early = routes.map(([id, message, text]) => event("task_started", {}, id) +
      event("user_message", { message }, id) + routeReply(id, text) + event("task_complete", {}, id));
    const later = Array.from({ length: 14 }, (_, i) => {
      const id = "revision" + i;
      return event("task_started", {}, id) + event("user_message", { message: "核对车站 " + (i + 1) }, id) +
        event("agent_message", { message: "车站 " + (i + 1) + " 坐标已核对。", phase: "final_answer" }, id) +
        event("task_complete", {}, id);
    });
    return fs.writeFile(rollout(8), row("session_meta", { id: thread(8), name: "复查南北路线", cwd: "/ui/City Atlas", source: "cli" }) +
      early.join("") + later.join(""));
  }
  if (action === "route-hide") {
    return fs.appendFile(rollout(8), routeReply("north", "北线需要重新测量 north-loop", { display: { mode: "hide" } }));
  }
  if (action === "branch") {
    const meta = { cwd: "/ui/City Atlas", source: "cli", history_mode: "paginated" };
    const base = row("session_meta", { ...meta, id: thread(6), name: "原版地图" }) +
      event("task_started", {}, "inherited") + event("user_message", { message: "查看路线版本" }, "inherited") +
      originalReply() + event("task_complete", {}, "inherited");
    await fs.writeFile(rollout(6), base);
    const edits = Array.from({ length: 14 }, (_, i) => {
      const id = "edit" + i;
      return event("task_started", {}, id) + event("user_message", { message: "检查路线 " + (i + 1) }, id) +
        event("agent_message", { message: "路线 " + (i + 1) + " 可用。", phase: "final_answer" }, id) +
        event("task_complete", {}, id);
    });
    return fs.writeFile(rollout(7), row("session_meta", { ...meta, id: thread(7), name: "地图修改版",
      forked_from_id: thread(6), history_base: { thread_id: thread(6), end_ordinal_exclusive: 5,
        end_byte_offset: Buffer.byteLength(base) } }) + edits.join(""));
  }
  if (action === "branch-hide") return fs.appendFile(rollout(6), originalReply({ display: { mode: "hide" } }));
  if (action === "directory") {
    const entries = Array.from({ length: 16 }, (_, index) => {
      const n = index + 1;
      const id = "release" + n;
      const result = n === 2 ? [
        "\n\n**进站前**\n\n下载了市中心和河西两片区域的地图。清单里有 128 个切片，其中 96 个已经写入缓存，剩下的 32 个等网络恢复后再下载。",
        "\n\n**经过隧道**\n\n切到飞行模式后，已收藏的路线和站点名称仍然可见。地图停在最后一次定位的位置，缩放和拖动都正常。退出应用再打开，收藏和下载进度都还在。",
        "\n\n**重新联网**\n\n先切到蜂窝网络。设置中只允许通过无线局域网下载，所以任务继续等待。连上车站的无线网后，手机只请求了缺少的 32 个切片。校验过程中检测到一个不完整文件，重试后内容与清单一致。",
        "\n\n**复查**\n\n再次断开网络，从车站步行到河边，沿途各级缩放都没有出现空白。旧地图在新版本通过校验后才被清理。",
        "\n\n隧道恢复成功 tunnel-resumed",
      ].join("") : "";
      return event("task_started", {}, id) +
        event("user_message", { message: "第 " + n + " 轮检查项目" }, id) +
        event("agent_message", { message: "第 " + n + " 轮检查通过。" + result, phase: "final_answer" }, id) +
        event("task_complete", {}, id);
    });
    return fs.writeFile(rollout(5), row("session_meta", { id: thread(5), name: "地图发布记录",
      cwd: "/ui/City Atlas", source: "cli" }) + entries.join(""));
  }
  if (action === "steer") {
    return fs.appendFile(rollout(0), event("user_message", { message: "还要检查省电模式下的下载。" }));
  }
  if (action === "steer-complete") {
    return fs.appendFile(rollout(0), answer("省电模式下可以手动继续下载。") + event("task_complete"));
  }
  if (action === "next-release") {
    return fs.appendFile(rollout(5), event("task_started", {}, "release17") +
      event("user_message", { message: "第 17 轮检查项目" }, "release17"));
  }
  if (action === "release-steer") {
    return fs.appendFile(rollout(5), event("user_message", { message: "检查省电模式 map-power" }, "release17"));
  }
  if (action === "complete") {
    return fs.appendFile(rollout(1), answer("断网重试通过。恢复网络后，只下载缺失的地图切片。") + event("task_complete"));
  }
  if (action === "late-command") {
    return fs.appendFile(rollout(1), event("item_completed", {
      item: { id: "verify", type: "CommandExecution", status: "completed",
        command: "cat Tests/OfflineMap.log", exit_code: 0 },
    }));
  }
  if (action === "correct-command") {
    // Same turn, ID, status and command length as the original offline-map step.
    return fs.appendFile(rollout(1), event("item_completed", {
      item: { id: "command", type: "CommandExecution", status: "completed",
        command: "npm test -- offline-gpx", exit_code: 0 },
    }));
  }
  if (action === "restart") {
    return fs.appendFile(rollout(1), event("task_started", {}, "second") +
      event("user_message", { message: "再测一次切换网络的情况。" }, "second"));
  }
  if (action !== "reset") return;
  await Promise.all([5, 6, 7, 8, 9].map(n => fs.rm(rollout(n), { force: true })));
  const records = [
    ["优化离线地图", "帮我检查离线地图，地铁里断网后还能继续下载吗？",
      answer("已确认收藏的路线保存在本机。正在检查断点续传和缓存清理。")],
    ["断点续传", "模拟地铁里断网，检查下载能否从原位置继续。",
      event("item_completed", { item: { id: "command", type: "CommandExecution", status: "completed",
        command: "npm test -- offline-map", exit_code: 0 } }) +
      event("agent_message", { message: "已缓存 128 个地图切片，正在模拟网络中断。", phase: "commentary" })],
    ["收藏路线", "确认离线更新后仍能打开已收藏的路线。", answer("收藏列表和路线详情都能正常打开。") + event("task_complete")],
    ["缓存清理", "检查空间不足时会优先清理哪些文件。", event("task_complete", { error: { message: "测试设备空间不足" } })],
    ["资源校验", "核对下载文件的完整性。", answer("已校验本地文件。") + event("task_complete")],
  ];
  await Promise.all(records.map(([name, message, activity], i) => fs.writeFile(rollout(i),
    row("session_meta", { id: thread(i), name, cwd: "/ui/City Atlas", source: "cli",
      ...(i ? { parent_thread_id: thread(i === 4 ? 1 : 0), agent_nickname: name } : {}) }) +
    event("task_started") + event("user_message", { message }) + activity)));
}
// CV is a virtual workspace. Never list the fixture's private queue, state or session files.
const workspace = new Map([
  ["/ui/CV", ["Docs", "Drafts", "CachePolicy.swift"]],
  ["/ui/CV/Docs", ["Release.md"]],
  ["/ui/CV/Drafts", []],
]);
const policy = ["struct CachePolicy {", "    let resumeDownloads = true", "    let retryLimit = 3",
  "    let verifyChecksum = true", "}"];
const longPolicy = [...policy.slice(0, 3), ...Array.from({ length: 48 }, (_, i) => "    // Coverage " + (i + 1)), ...policy.slice(3)];
const previewFiles = {
  "CV/CachePolicy.swift": policy.join("\n") + "\n",
  "CV/Docs/Release.md": "# 离线地图发布说明\n\n断网重连后只补齐缺失的地图切片。\n",
  "guide.md": "# 实际界面截图\n\n这是内置 Markdown 文档。\n\n![预览图片](picture.png)\n\n[打开 HTML](page.html)\n\n[播放 GIF](animation.gif)\n\n[打开 PPT](slides.pptx)\n\n[预览失败后重试](retry.html)\n",
  "retry.html": "<h1>重试预览成功</h1><p id='network'>尚未执行脚本</p><script>fetch('http://127.0.0.1:18089/forbidden-network').then(()=>document.querySelector('#network').textContent='不应允许网络').catch(()=>document.querySelector('#network').textContent='网络已隔离')</script>",
  "page.html": "<!doctype html><meta name='viewport' content='width=device-width,initial-scale=1'><link rel='stylesheet' href='style.css'><h1>HTML 预览成功</h1><img width='160' src='picture.png'><p id='state'>静态模式</p><button onclick=\"document.querySelector('#state').textContent='交互成功'\">测试交互</button>",
  "style.css": "body{font:24px system-ui;background:#e5f4ef;padding:20px;color:#126154}img{border:3px solid #126154}",
};
const publicFiles = new Set([...Object.keys(previewFiles), "picture.png", "animation.gif", "slides.pptx"].map(name => "/ui/" + name));
await fs.mkdir(path.join(root, "CV", "Docs"), { recursive: true });
for (const [name, content] of Object.entries(previewFiles)) await fs.writeFile(path.join(root, name), content);
await fs.copyFile(new URL("../../../docs/design/screenshots/light-home.png", import.meta.url), path.join(root, "picture.png"));
await fs.copyFile(new URL("fixtures/preview.gif", import.meta.url), path.join(root, "animation.gif"));
await fs.copyFile(new URL("fixtures/preview.pptx", import.meta.url), path.join(root, "slides.pptx"));
let sequence = 0;
const makeQueue = () => new MessageQueue({ file: path.join(root, `queue-${sequence++}.json`), inspect: async () => ({ busy: true }), send: async () => { throw new Error("Fixture never dispatches real turns"); } });
let queue = makeQueue();
let fault = {};
let forbiddenRequests = 0;
let indexReads = 0;
let healthReads = 0;
let approvalWrites = 0;
let messageWrites = 0, stopWrites = 0, stopTarget = null, queueEdits = 0;
let mockApproval = null;
const reviewRequest = {
  id: "review", method: "item/commandExecution/requestApproval", threadId: "workspace-1-0",
  turnId: "workspace-turn", itemId: "workspace-check", reason: "需要下载最新路网，更新离线地图。",
  command: "npm run maps:update", cwd: "/ui/City Atlas", kind: "humanCommand", requestKey: "ui-review",
  availableDecisions: ["accept", "acceptForSession", "decline", "cancel"],
  permissionDetails: [{ access: "network" }, { access: "write", targets: ["/ui/City Atlas/Maps"] },
    { access: "deny", targets: ["[glob] **/.env"] }],
};
const eventStreams = new Set();
const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, "http://localhost");
  if (url.pathname === "/api/events") {
    eventStreams.add(res);
    res.on("close", () => eventStreams.delete(res));
  }
  if (url.pathname === "/fixture-control") {
    if (req.method === "POST") {
      let text = ""; for await (const chunk of req) text += chunk;
      const input = JSON.parse(text);
      if (input.reset) {
        queue = makeQueue(); forbiddenRequests = 0; approvalWrites = 0; messageWrites = stopWrites = queueEdits = 0; stopTarget = null;
        mockApproval = input.approval ? reviewRequest : null;
      }
      if (input.history) await updateHistory(input.history);
      if (input.goal) updateGoal(input.goal);
      if (input.readStates) await updateReadFixture(input.readStates);
      if (input.account) await switchAccount(input.account);
      if (input.seedEditor) await queue.add(remoteAccount.id, { id: "walk-later", message: "walk later" });
      if (input.concurrentEdit) {
        const [item] = (await queue.list("ui-CV")).items;
        await queue.update("ui-CV", { action: "edit", id: item.id, message: input.concurrentEdit });
      }
      if (input.question) updateQuestion(input.question);
      if (input.checkpoint) checkpoint(input.checkpoint);
      fault = input;
    }
    const snapshot = await queue.list("ui-CV");
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ forbiddenRequests, goalReads, indexReads, healthReads, readWrites, stateQueries, approvalWrites, messageWrites, stopWrites, stopTarget, queueEdits, questionWrites, correctAnswers, decisions, items: snapshot.items })); return;
  }
  if (url.pathname === "/forbidden-network") { forbiddenRequests++; res.end("forbidden"); return; }
  if (fault.fastMessage && req.method === "POST" && url.pathname === "/api/threads/ui-CV/message") {
    for await (const _ of req) {} // Deliver the acknowledgement without a turn-start notification.
    messageWrites++;
    if (fault.holdFirstMessage) {
      const limit = Date.now() + 12000;
      while (fault.holdFirstMessage && Date.now() < limit) await new Promise(resolve => setTimeout(resolve, 25));
    }
    res.writeHead(202, { "content-type": "application/json" }); res.end('{"turn":{"id":"fast-turn"}}'); return;
  }
  if (fault.fastMessage && req.method === "GET" && url.pathname === "/api/threads/ui-CV") {
    const turn = { id: "fast-turn", status: stopWrites ? "interrupted" : "inProgress", items: [] };
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ thread: { id: "ui-CV", status: { type: stopWrites ? "idle" : "active" } }, turns: [turn] })); return;
  }
  if (req.method === "POST" && url.pathname === "/api/threads/ui-CV/stop") {
    let text = ""; for await (const chunk of req) text += chunk;
    stopWrites++;
    stopTarget = JSON.parse(text).expectedTurnId ?? null;
    if (fault.slowStop) await new Promise(resolve => setTimeout(resolve, 750));
    res.writeHead(200, { "content-type": "application/json" }); res.end('{"ok":true}'); return;
  }
  if (fault.approval && req.method === "GET" && url.pathname === "/api/approvals") {
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ data: mockApproval ? [mockApproval] : [] })); return;
  }
  if (fault.approval && req.method === "POST" && url.pathname === "/api/approvals/review/respond") {
    let body = ""; for await (const chunk of req) body += chunk;
    const input = JSON.parse(body);
    approvalWrites++;
    if (!mockApproval || mockApproval.requestKey !== input.requestKey || input.decision !== "accept") {
      res.writeHead(409); res.end(); return;
    }
    if (fault.approval === "retry" && approvalWrites === 1) {
      res.writeHead(503, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: "暂时无法连接到审批服务。" })); return;
    }
    mockApproval = null;
    if (fault.approval === "lost") { res.destroy(); return; }
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ ok: true, decision: input.decision })); return;
  }
  if (req.method === "GET" && url.pathname === "/api/health") {
    healthReads++;
    if (fault.healthUnavailable) {
      res.writeHead(503, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: "Health check unavailable" })); return;
    }
  }
  if (fault.threadOffline && req.method === "GET" && remoteAccount &&
      [`/api/threads/${remoteAccount.id}`, `/api/threads/${remoteAccount.id}/stream`].includes(url.pathname)) {
    res.writeHead(503, { "content-type": "application/json" });
    res.end(JSON.stringify({ error: "Thread temporarily unavailable" })); return;
  }
  if (req.method === "GET" && url.pathname === "/api/read-states" && fault.readStates === "offline") {
    res.writeHead(503, { "content-type": "application/json" });
    res.end(JSON.stringify({ error: "Read state temporarily unavailable" })); return;
  }
  if (req.method === "GET" && url.pathname.endsWith("/message-index")) indexReads++;
  if ((req.method === "POST" && (/^\/api\/inputs\/26[12]\/respond$/.test(url.pathname)
        || url.pathname === "/api/approvals/263/respond"))
      || (req.method === "GET" && url.pathname === "/api/search/messages")) {
    if (url.searchParams.get("q") === "south-loop") await new Promise(resolve => setTimeout(resolve, 1600));
    return handle(req, res, url).catch(error => errorResponse(res, error));
  }
  if ((req.method === "GET" && (/^\/api\/(projects|events|approvals|inputs|health|read-states)$/.test(url.pathname)
      || /^\/api\/threads\/[\da-f-]+(?:\/stream|\/goal|\/message-index|\/turns\/\w+)?$/.test(url.pathname)))
      || (req.method === "POST" && /^\/api\/threads\/[\da-f-]+\/(lease|read-state)$/.test(url.pathname))) {
    return handle(req, res, url).catch(error => errorResponse(res, error));
  }
  const match = url.pathname.match(/^\/api\/threads\/([^/]+)\/queue$/);
  if (match) {
    try {
      let result;
      if (req.method === "GET") result = await queue.list(match[1]);
      else {
        let text = ""; for await (const chunk of req) text += chunk;
        const data = JSON.parse(text);
        if (data.action === "edit") {
          queueEdits++;
          if (fault.busyEditor) throw Object.assign(new Error("另一台设备正在操作，请稍后重试。"), { status: 409 });
        }
        if (!data.action && fault.delayFirstEnqueue) {
          fault.delayFirstEnqueue = false;
          await new Promise(resolve => setTimeout(resolve, 4500));
        }
        result = data.action ? await queue.update(match[1], data) : await queue.add(match[1], data);
        if (data.action === "edit" && fault.editBeforeReply) {
          let newer = await queue.update(match[1], { action: "edit", id: data.id, message: fault.editBeforeReply });
          if (fault.cancelBeforeReply) newer = await queue.update(match[1], { action: "cancel", id: data.id });
          const payload = JSON.stringify({ threadId: match[1], ...newer });
          for (const stream of eventStreams) stream.write(`event: queue/changed\ndata: ${payload}\n\n`);
          await new Promise(resolve => setTimeout(resolve, 850));
        }
        if (fault.dropQueueReplies) { res.destroy(); return; }
      }
      res.writeHead(200, { "content-type": "application/json" }); res.end(JSON.stringify(result));
    } catch (error) { errorResponse(res, error); }
    return;
  }
  const requested = url.searchParams.get("path");
  if (req.method === "GET" && url.pathname === "/api/files" && workspace.has(requested)) {
    if (fault.failDirectoryOnce && requested === "/ui/CV/Docs") {
      fault.failDirectoryOnce = false;
      res.writeHead(503, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: "目录暂时不可用" })); return;
    }
    const entries = workspace.get(requested).map(name => {
      const path = requested + "/" + name;
      return workspace.has(path) ? { name, path, type: "directory" }
        : { name, path, type: "file", size: Buffer.byteLength(previewFiles[path.slice(4)]) };
    });
    res.writeHead(200, { "content-type": "application/json", "cache-control": "no-store" });
    res.end(JSON.stringify({ path: requested, entries })); return;
  }
  if (req.method === "GET" && url.pathname === "/api/review" && requested === "/ui/CV") {
    const current = fault.longReview ? longPolicy : policy;
    const lines = [
      { kind: "context", lineNumber: 1, text: policy[0] },
      { kind: "deletion", lineNumber: 2, text: "    let resumeDownloads = false" },
      { kind: "addition", lineNumber: 2, text: policy[1] },
      { kind: "context", lineNumber: 3, text: policy[2] },
    ];
    res.writeHead(200, { "content-type": "application/json", "cache-control": "no-store" });
    res.end(JSON.stringify({ path: requested, base: "main", generatedAt: 1, files: [
      { path: "CachePolicy.swift", status: "modified", binary: false, additions: 1, deletions: 1,
        oldLineCount: current.length, newLineCount: current.length, lines,
        newContentSHA256: hash("sha256", current.join("\n") + "\n") },
    ] })); return;
  }
  if (req.method !== "GET" || url.pathname !== "/api/file") { res.writeHead(404); res.end(); return; }
  if (requested === "/ui/CV/CachePolicy.swift" && fault.longReview) {
    const content = longPolicy.slice();
    if (fault.changeHiddenLineOnce) {
      fault.changeHiddenLineOnce = false;
      content[4] = "    // Rewritten after review";
    }
    res.writeHead(200, { "content-type": "text/plain", "cache-control": "no-store" });
    res.end(content.join("\n") + "\n"); return;
  }
  const previewRoot = url.searchParams.get("previewRoot");
  if (!publicFiles.has(requested) || (previewRoot !== null && previewRoot !== "/ui" && !workspace.has(previewRoot))) {
    res.writeHead(403); res.end(); return;
  }
  if (fault.failHTMLResource && url.searchParams.get("path") === "/ui/retry.html" && url.searchParams.has("previewRoot")) {
    fault.failHTMLResource = false;
    res.writeHead(503, { "content-type": "application/json" }); res.end(JSON.stringify({ error: "模拟文件请求失败" })); return;
  }
  for (const key of ["path", "previewRoot"]) {
    const value = url.searchParams.get(key);
    if (value?.startsWith("/ui/")) url.searchParams.set(key, path.join(root, value.slice(4)));
    else if (value === "/ui") url.searchParams.set(key, root);
  }
  handle(req, res, url).catch(error => errorResponse(res, error));
});
server.listen(18089, "127.0.0.1", () => console.log("Preview fixture: 127.0.0.1:18089"));
process.on("SIGTERM", () => {
  stopWatch();
  server.close(async () => { await fs.rm(root, { recursive: true, force: true }); process.exit(0); });
  server.closeAllConnections();
});
