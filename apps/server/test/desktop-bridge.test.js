import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import net from "node:net";
import crypto from "node:crypto";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { desktopApp, desktopStatus, probeDesktopBridge } from "../src/desktop-connection.js";

test("Desktop connection requires an outbound loopback socket owned by the app or its framework helpers", async () => {
  const root = `${desktopApp}/Contents`;
  const helper = `${root}/Frameworks/Codex Framework.framework/Helpers/Codex (Aperitif).app/Contents/MacOS/Codex (Aperitif)`;
  const cli = `${root}/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex`;
  const ps = [
    `  12 11 ${helper}`,
    `  10 1 ${root}/MacOS/ChatGPT`,
    `  11 10 ${helper}`,
    `  13 12 ${cli}`,
    `  14 1 ${helper}`,
    `  15 13 ${root}/Resources/cua_node/bin/node`,
    "  16 10 /bin/zsh",
  ].join("\n");
  let command = `${cli} -c test=true app-server --analytics-default-enabled`;
  let sockets = "n127.0.0.1:49100->127.0.0.1:3456\n";
  const run = async (file, args) => {
    if (file === "/bin/ps") {
      if (!args.includes("-p")) return { stdout: ps };
      assert.equal(args[1], "13");
      return { stdout: command };
    }
    assert.equal(file, "/usr/sbin/lsof");
    assert.equal(args[args.indexOf("-p") + 1], "10,11,12");
    assert.ok(args.includes("-sTCP:ESTABLISHED") && args.includes("-iTCP:3456"));
    if (!sockets) throw Object.assign(new Error("No results"), { code: 1 });
    return { stdout: sockets };
  };
  assert.deepEqual(await desktopStatus(run, 3456), { running: true, connected: true, standalone: true });
  sockets = "n127.0.0.1:3456->127.0.0.1:49000\nn127.0.0.1:49100->192.0.2.1:3456\n";
  assert.deepEqual(await desktopStatus(run, 3456), { running: true, connected: false, standalone: true });
  sockets = "";
  for (const suffix of ["proxy --sock /tmp/mock", "daemon", "--listen unix://"]) {
    command = `${cli} app-server ${suffix}`;
    assert.deepEqual(await desktopStatus(run, 3456), { running: true, connected: false, standalone: false });
  }
  const noApp = async () => ({ stdout: `11 10 ${helper}\n12 11 ${cli}` });
  assert.deepEqual(await desktopStatus(noApp, 3456), { running: false, connected: false, standalone: false });
});

test("Desktop probe completes initialization without thread calls and redacts upstream errors", async t => {
  const methods = [];
  let response = { id: 1, result: { userAgent: "test" } };
  t.mock.method(globalThis, "WebSocket", function () {
    const client = {
      send(data) {
        const { method } = JSON.parse(data);
        methods.push(method);
        if (method === "initialize") queueMicrotask(() => this.onmessage({ data: JSON.stringify(response) }));
      },
      close() {},
    };
    queueMicrotask(() => client.onopen());
    return client;
  });
  await probeDesktopBridge("ws://127.0.0.1:3456/private");
  assert.deepEqual(methods, ["initialize", "initialized"]);
  for (response of [{ id: 1, error: { message: "private" } }, { id: 1, result: {} }]) {
    await assert.rejects(probeDesktopBridge("ws://127.0.0.1:3456/private"), { message: "桥接 app-server 初始化失败。" });
  }
});

for (const useCodexHome of [false, true]) {
test(`desktop bridge authenticates and forwards using ${useCodexHome ? "CODEX_HOME" : "an explicit socket"}`, async () => {
  // macOS Unix socket paths must stay below 104 bytes, including the filename.
  const dir = await fs.mkdtemp(path.join(process.platform === "darwin" ? "/tmp" : os.tmpdir(), "cloudex-db-"));
  const upstreamPath = useCodexHome ? path.join(dir, "app-server-control", "app-server-control.sock") : path.join(dir, "upstream.sock");
  await fs.mkdir(path.dirname(upstreamPath), { recursive: true });
  const token = crypto.randomBytes(32).toString("base64url");
  await fs.writeFile(path.join(dir, "desktop-bridge-token"), token);
  const upstreamSockets = new Set();
  const upstream = net.createServer((socket) => {
    upstreamSockets.add(socket);
    socket.on("close", () => upstreamSockets.delete(socket));
    let data = Buffer.alloc(0);
    socket.on("data", (chunk) => {
      data = Buffer.concat([data, chunk]);
      const end = data.indexOf("\r\n\r\n");
      if (end < 0) return;
      assert.match(data.toString("ascii", 0, end), new RegExp(`GET /${token} HTTP/1.1`));
      const key = data.toString("ascii", 0, end).match(/Sec-WebSocket-Key: ([^\r\n]+)/i)?.[1];
      const accept = crypto.createHash("sha1").update(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest("base64");
      socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
      socket.removeAllListeners("data");
      socket.on("data", (frame) => {
        if ((frame[0] & 0x0f) === 1) socket.write(Buffer.from([0x81, 0x02, 0x4f, 0x4b]));
      });
    });
  });
  upstream.listen(upstreamPath);
  await once(upstream, "listening");
  const reserve = net.createServer();
  reserve.listen(0, "127.0.0.1");
  await once(reserve, "listening");
  const port = reserve.address().port;
  await new Promise((resolve) => reserve.close(resolve));
  const bridge = spawn(process.execPath, [new URL("../bin/desktop-bridge.js", import.meta.url).pathname], {
    cwd: dir,
    env: { ...process.env, CLOUDEX_STATE_DIR: dir, CODEX_HOME: dir, CODEX_CONTROL_SOCKET: useCodexHome ? "" : upstreamPath,
      CLOUDEX_DESKTOP_BRIDGE_PORT: String(port), CLOUDEX_BRIDGE_SETENV: "0" },
  });
  try {
    await new Promise((resolve, reject) => {
      bridge.stdout.once("data", resolve);
      bridge.once("exit", (code) => reject(new Error(`bridge exited ${code}`)));
    });
    const denied = await new Promise((resolve) => {
      const socket = net.createConnection(port, "127.0.0.1");
      socket.once("data", (data) => { socket.destroy(); resolve(data.toString()); });
      socket.once("connect", () => socket.write("GET /wrong HTTP/1.1\r\nHost: localhost\r\n\r\n"));
    });
    assert.match(denied, /^HTTP\/1\.1 403/);
    const ws = new WebSocket(`ws://127.0.0.1:${port}/${token}`);
    await new Promise((resolve, reject) => { ws.onopen = resolve; ws.onerror = reject; });
    const reply = new Promise((resolve, reject) => { ws.onmessage = (event) => resolve(event.data); ws.onerror = reject; });
    ws.send("ping");
    assert.equal(await reply, "OK");
    ws.close();
  } finally {
    bridge.kill("SIGTERM");
    if (bridge.exitCode === null && bridge.signalCode === null) await once(bridge, "exit");
    for (const socket of upstreamSockets) socket.destroy();
    await new Promise(resolve => upstream.close(resolve));
    await fs.rm(dir, { recursive: true, force: true });
  }
});
}
