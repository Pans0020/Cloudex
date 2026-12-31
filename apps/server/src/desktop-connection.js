export const desktopApp = '/Applications/ChatGPT.app';

export async function desktopProcesses(run) {
  // comm keeps paths with spaces intact and avoids inspecting unrelated command arguments.
  const { stdout } = await run('/bin/ps', ['-xww', '-o', 'pid=,ppid=,comm=']);
  const rows = [...stdout.matchAll(/^[ \t]*(\d+)[ \t]+(\d+)[ \t]+(.+)$/gm)];
  const main = `${desktopApp}/Contents/MacOS/ChatGPT`;
  const owners = new Set(rows.filter(([, , , exe]) => exe === main).map(([, pid]) => pid));
  // Desktop can open its sockets in a nested framework helper such as Codex (Aperitif).
  for (let before = 0; before !== owners.size;) {
    before = owners.size;
    for (const [, pid, parent, exe] of rows) {
      if (owners.has(parent) && exe.startsWith(`${desktopApp}/Contents/Frameworks/`)) owners.add(pid);
    }
  }
  const cli = rows.filter(([, , parent, exe]) => owners.has(parent) && exe.endsWith('/codex'));
  return { owners: [...owners], cli: cli.map(([, pid]) => pid) };
}

export async function desktopStatus(run, port) {
  const { owners, cli } = await desktopProcesses(run);
  if (!owners.length) return { running: false, connected: false, standalone: false };
  let connected = false;
  try {
    const { stdout } = await run('/usr/sbin/lsof', [
      '-nP', '-a', '-p', owners.join(','), `-iTCP:${port}`, '-sTCP:ESTABLISHED', '-Fn',
    ]);
    // lsof's port filter also selects an inbound connection on the same local port.
    connected = stdout.split('\n').some(line => line.startsWith('n') && line.endsWith(`->127.0.0.1:${port}`));
  } catch (error) {
    if (error.code !== 1 || error.stderr) throw error;
  }
  let standalone = false;
  if (cli.length) {
    const { stdout } = await run('/bin/ps', ['-p', cli.join(','), '-ww', '-o', 'command=']);
    standalone = stdout.split('\n').some(line =>
      /\sapp-server(?:\s+-|$)/.test(line) && !/\s--listen[ =]/.test(line));
  }
  return { running: true, connected, standalone };
}

export function probeDesktopBridge(url) {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(url);
    const timer = setTimeout(() => finish('桥接 app-server 初始化超时。'), 5000);
    function finish(message) {
      clearTimeout(timer);
      ws.onmessage = ws.onclose = ws.onerror = null;
      ws.close();
      if (message) reject(new Error(message));
      else resolve();
    }
    ws.onopen = () => ws.send(JSON.stringify({ id: 1, method: 'initialize', params: {
      clientInfo: { name: 'cloudex-desktop-connect', version: '1' }, capabilities: { experimentalApi: true },
    } }));
    ws.onerror = ws.onclose = () => finish('本机桥接服务不可用或连接提前关闭。');
    ws.onmessage = event => {
      let reply;
      try { reply = JSON.parse(event.data); } catch { return finish('桥接 app-server 返回无效 JSON。'); }
      if (reply?.id !== 1) return;
      if (reply.error || typeof reply.result?.userAgent !== 'string') return finish('桥接 app-server 初始化失败。');
      ws.send(JSON.stringify({ method: 'initialized' }));
      finish();
    };
  });
}
