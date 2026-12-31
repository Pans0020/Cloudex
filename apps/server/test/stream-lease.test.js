import test from "node:test";
import assert from "node:assert/strict";
import { EventEmitter } from "node:events";

Object.assign(process.env, {
  AUTH_TOKEN: "lease-test", CLOUDEX_AGENT_PROVIDER: "codex", CLOUDEX_HISTORY_SOURCE: "api-only",
  CODEX_BIN: "/no-codex", CODEX_HOME: "/no-codex-home",
});
const { handle, errorResponse, renewThreadLease, subscribe } = await import("../src/server.js");
const first = "d469c8bc-b8d7-4e81-8bbe-e9f9d6702723";
const second = "12d8674e-88f9-439c-a8e9-aacfe76433e5";

function response(lateClose = false) {
  const res = new EventEmitter();
  res.destroyed = false;
  res.chunks = [];
  res.writeHead = status => { res.status = status; };
  res.write = chunk => res.chunks.push(chunk);
  res.end = chunk => { res.body = JSON.parse(chunk); };
  res.destroy = () => {
    res.destroyed = true;
    if (!lateClose) res.emit("close");
  };
  return res;
}

async function route(t, path, status = 200, res = response()) {
  const method = path.includes("/lease?") || path.endsWith("/lease") ? "POST" : "GET";
  const req = { method, headers: { authorization: "Bearer lease-test" } };
  t.after(() => res.emit("close"));
  await handle(req, res, new URL("http://localhost/api/threads/" + path)).catch(error => errorResponse(res, error));
  assert.equal(res.status, status, path);
  if (method === "POST" && status === 200) assert.deepEqual(res.body, {});
  return res;
}

test("silent phone streams expire unless the app renews their lease", t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const res = response();
  subscribe("lease-test", res, true);
  renewThreadLease("lease-test", 100);
  t.mock.timers.tick(50);
  renewThreadLease("lease-test", 100);
  t.mock.timers.tick(70);
  assert.equal(res.destroyed, false);
  t.mock.timers.tick(50);
  assert.equal(res.destroyed, true);
});

test("a phone renews only its own stream on its own thread, leaving passive subscribers alone", async t => {
  t.mock.timers.enable({ apis: ["setTimeout", "setInterval"] });
  const a = await route(t, `shared/stream?view=mobile&lease=1&leaseId=${first.toUpperCase()}`);
  const b = await route(t, `shared/stream?lease=1&leaseId=${second}`);
  const other = await route(t, `other/stream?lease=1&leaseId=${first}`);
  const legacy = await route(t, "shared/stream?lease=1");
  const cli = await route(t, "shared/stream");
  t.mock.timers.tick(15_000);
  await route(t, `shared/lease?leaseId=${first}`);
  t.mock.timers.tick(6_000);
  assert.deepEqual([a, b, other, legacy, cli].map(res => res.destroyed), [false, true, true, true, false]);
  await route(t, `shared/lease?leaseId=${second}`);
  t.mock.timers.tick(15_000);
  assert.equal(a.destroyed, true);
  assert.equal(cli.destroyed, false);
  assert.ok(cli.chunks.filter(chunk => chunk.startsWith(": keep-alive")).length >= 2);
});

test("legacy renewals affect only legacy leased streams", async t => {
  t.mock.timers.enable({ apis: ["setTimeout", "setInterval"] });
  const legacy = await route(t, "legacy/stream?lease=1");
  const phone = await route(t, `legacy/stream?lease=1&leaseId=${first}`);
  const cli = await route(t, "legacy/stream");
  t.mock.timers.tick(10_000);
  await route(t, "legacy/lease");
  t.mock.timers.tick(11_000);
  assert.equal(legacy.destroyed, false);
  assert.equal(phone.destroyed, true);
  t.mock.timers.tick(10_000);
  assert.equal(legacy.destroyed, true);
  await route(t, "legacy/lease");
  t.mock.timers.tick(21_000);
  assert.equal(cli.destroyed, false);
});

test("a late close from the previous connection cannot cancel its replacement's timer", async t => {
  t.mock.timers.enable({ apis: ["setTimeout", "setInterval"] });
  const path = `reconnect/stream?lease=1&leaseId=${first}`;
  const old = await route(t, path, 200, response(true));
  t.mock.timers.tick(10_000);
  const current = await route(t, path);
  t.mock.timers.tick(11_000);
  assert.equal(old.destroyed, true);
  assert.equal(old.chunks.some(chunk => chunk.startsWith(": keep-alive")), false);
  old.emit("close");
  assert.equal(current.destroyed, false);
  await route(t, `reconnect/lease?leaseId=${first}`);
  t.mock.timers.tick(10_000);
  assert.equal(current.destroyed, false);
  t.mock.timers.tick(11_000);
  assert.equal(current.destroyed, true);
});

test("invalid or ambiguous lease IDs cannot open a stream or renew legacy subscribers", async t => {
  t.mock.timers.enable({ apis: ["setTimeout", "setInterval"] });
  const legacy = await route(t, "invalid/stream?lease=1");
  t.mock.timers.tick(10_000);
  for (const id of ["", "not-a-uuid", first + "&leaseId=" + second]) {
    await route(t, `invalid/stream?lease=1&leaseId=${id}`, 422);
    await route(t, `invalid/lease?leaseId=${id}`, 422);
  }
  await route(t, `invalid/stream?leaseId=${first}`, 422);
  t.mock.timers.tick(11_000);
  assert.equal(legacy.destroyed, true);
});
