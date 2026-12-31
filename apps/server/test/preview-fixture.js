// Isolated UI files, never starts Codex or indexes real sessions.
import http from "node:http";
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
async function updateHistory(action) {
  if (action === "complete") {
    return fs.appendFile(rollout(1), answer("断网重试通过。恢复网络后，只下载缺失的地图切片。") + event("task_complete"));
  }
  if (action === "late-command") {
    return fs.appendFile(rollout(1), event("item_completed", {
      item: { id: "verify", type: "CommandExecution", status: "completed",
        command: "cat Tests/OfflineMap.log", exit_code: 0 },
    }));
  }
  if (action === "restart") {
    return fs.appendFile(rollout(1), event("task_started", {}, "second") +
      event("user_message", { message: "再测一次切换网络的情况。" }, "second"));
  }
  if (action !== "reset") return;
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
for (const [name, content] of Object.entries({
  "guide.md": "# 实际界面截图\n\n这是内置 Markdown 文档。\n\n![预览图片](picture.png)\n\n[打开 HTML](page.html)\n\n[播放 GIF](animation.gif)\n\n[打开 PPT](slides.pptx)\n\n[预览失败后重试](retry.html)\n",
  "retry.html": "<h1>重试预览成功</h1><p id='network'>尚未执行脚本</p><script>fetch('http://127.0.0.1:18089/forbidden-network').then(()=>document.querySelector('#network').textContent='不应允许网络').catch(()=>document.querySelector('#network').textContent='网络已隔离')</script>",
  "page.html": "<!doctype html><meta name='viewport' content='width=device-width,initial-scale=1'><link rel='stylesheet' href='style.css'><h1>HTML 预览成功</h1><img width='160' src='picture.png'><p id='state'>静态模式</p><button onclick=\"document.querySelector('#state').textContent='交互成功'\">测试交互</button>",
  "style.css": "body{font:24px system-ui;background:#e5f4ef;padding:20px;color:#126154}img{border:3px solid #126154}",
})) await fs.writeFile(path.join(root, name), content);
await fs.copyFile(new URL("../../../docs/design/screenshots/light-home.png", import.meta.url), path.join(root, "picture.png"));
await fs.copyFile(new URL("fixtures/preview.gif", import.meta.url), path.join(root, "animation.gif"));
await fs.copyFile(new URL("fixtures/preview.pptx", import.meta.url), path.join(root, "slides.pptx"));
let sequence = 0;
const makeQueue = () => new MessageQueue({ file: path.join(root, `queue-${sequence++}.json`), inspect: async () => ({ busy: true }), send: async () => { throw new Error("Fixture never dispatches real turns"); } });
let queue = makeQueue();
let fault = {};
let forbiddenRequests = 0;
const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, "http://localhost");
  if (url.pathname === "/fixture-control") {
    if (req.method === "POST") {
      let text = ""; for await (const chunk of req) text += chunk;
      const input = JSON.parse(text);
      if (input.reset) { queue = makeQueue(); forbiddenRequests = 0; }
      if (input.history) await updateHistory(input.history);
      fault = input;
    }
    const snapshot = await queue.list("ui-CV");
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ forbiddenRequests, items: snapshot.items })); return;
  }
  if (url.pathname === "/forbidden-network") { forbiddenRequests++; res.end("forbidden"); return; }
  if ((req.method === "GET" && (/^\/api\/(projects|events|approvals|inputs|health)$/.test(url.pathname)
      || /^\/api\/threads\/[\da-f-]+(?:\/stream|\/turns\/\w+)?$/.test(url.pathname)))
      || (req.method === "POST" && /^\/api\/threads\/[\da-f-]+\/lease$/.test(url.pathname))) {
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
        if (!data.action && fault.delayFirstEnqueue) {
          fault.delayFirstEnqueue = false;
          await new Promise(resolve => setTimeout(resolve, 4500));
        }
        result = data.action ? await queue.update(match[1], data) : await queue.add(match[1], data);
        if (fault.dropQueueReplies) { res.destroy(); return; }
      }
      res.writeHead(200, { "content-type": "application/json" }); res.end(JSON.stringify(result));
    } catch (error) { errorResponse(res, error); }
    return;
  }
  if (url.pathname !== "/api/file") { res.writeHead(404); res.end(); return; }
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
