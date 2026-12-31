#!/usr/bin/env node
// Run --restart only after finishing Desktop tasks. --check never stops anything.
import fs from 'node:fs/promises';
import path from 'node:path';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { setTimeout as delay } from 'node:timers/promises';
import { config } from '../src/config.js';
import { desktopApp, desktopProcesses, desktopStatus, probeDesktopBridge } from '../src/desktop-connection.js';

const run = promisify(execFile);
const mode = process.argv[2] || '--check';
if (process.platform !== 'darwin' || !['--check', '--restart', '--rollback'].includes(mode)) {
  throw new Error('Usage on macOS: node apps/server/bin/connect-desktop.js --check|--restart|--rollback');
}
const port = Number(process.env.CLOUDEX_DESKTOP_BRIDGE_PORT || 8891);

async function bridgeURL() {
  const token = (await fs.readFile(path.join(config.stateDir, 'desktop-bridge-token'), 'utf8').catch(() => '')).trim();
  if (!/^[A-Za-z0-9_-]{40,}$/.test(token)) throw new Error('未找到有效的本机桥接令牌。');
  const url = `ws://127.0.0.1:${port}/${token}`;
  await probeDesktopBridge(url);
  console.log(`本机桥接 127.0.0.1:${port} 的 app-server 初始化通过。`);
  return url;
}

async function check() {
  const socket = await fs.stat(config.controlSocketPath).catch(() => null);
  console.log(socket?.isSocket() ? '已找到本机配置的 Unix 控制套接字。' : '未找到本机配置的 Unix 控制套接字。');
  const { running, connected, standalone } = await desktopStatus(run, port);
  if (!running) console.log('Desktop 未运行。');
  else {
    console.log(connected ? 'Desktop 已与本机桥接建立 TCP 连接。' : '未检测到 Desktop 与本机桥接的 TCP 连接。');
    if (standalone) console.log('检测到 Desktop 独立运行的 app-server。共用 CODEX_HOME 时可通过本地文件同步历史。');
    console.log('历史同步或 TCP 连接均不能确认某个会话已共享写入权限。');
  }
  await bridgeURL();
  if (!connected) {
    process.exitCode = 2;
    console.log('如需接入桥接，请先结束 Desktop 中的任务，再运行 node apps/server/bin/connect-desktop.js --restart。');
  }
}

async function desktopRunning() {
  return (await desktopProcesses(run)).owners.length > 0;
}

async function switchDesktop() {
  const url = mode === '--restart' ? await bridgeURL() : null;
  // Never force-kill: a failed/refused quit must not discard in-flight work.
  if (await desktopRunning()) await run('/usr/bin/osascript', ['-e', 'tell application id "com.openai.codex" to quit']);
  for (let attempt = 0; attempt < 20 && await desktopRunning(); attempt++) await delay(500);
  if (await desktopRunning()) throw new Error('Desktop 仍在运行，停止切换；请结束任务并正常退出后重试。');
  if (mode === '--rollback') {
    await run('/bin/launchctl', ['unsetenv', 'CODEX_APP_SERVER_WS_URL']);
    await run('/usr/bin/open', ['-a', desktopApp]);
    console.log('已取消共享服务覆盖并重新打开 Desktop。');
    return;
  }
  try {
    await run('/bin/launchctl', ['setenv', 'CODEX_APP_SERVER_WS_URL', url]);
    await run('/usr/bin/open', ['-a', desktopApp, '--env', `CODEX_APP_SERVER_WS_URL=${url}`, '--env', 'CODEX_APP_SERVER_FORCE_CLI=0']);
  } catch {
    // execFile errors include the full command line with the bridge token.
    throw new Error('无法设置桥接环境或打开 Desktop，请运行 --rollback 恢复。');
  }
  for (let attempt = 0; attempt < 20; attempt++) {
    if ((await desktopStatus(run, port)).connected) {
      console.log('已确认 Desktop 与本机桥接建立 TCP 连接。');
      return;
    }
    await delay(1000);
  }
  throw new Error('Desktop 已打开但尚未检测到桥接连接，请检查桥日志，必要时运行 --rollback。');
}

try {
  if (mode !== '--rollback' && (!Number.isInteger(port) || port < 1 || port > 65535)) throw new Error('桥接端口无效。');
  if (mode === '--check') await check();
  else await switchDesktop();
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
