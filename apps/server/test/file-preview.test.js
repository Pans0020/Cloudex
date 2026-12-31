import test, { after } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { EventEmitter } from "node:events";
import { Readable } from "node:stream";
const root = await fs.mkdtemp(path.join(os.tmpdir(), "cloudex-preview-test-"));
after(() => fs.rm(root, { recursive: true, force: true }));
const allowed = path.join(root, "allowed");
await fs.mkdir(allowed);
Object.assign(process.env, { HOME: root, USERPROFILE: root, CODEX_HOME: root, DEFAULT_CWD: allowed,
  CODEX_BIN: path.join(root, "no-codex"), CLOUDEX_HISTORY_SOURCE: "cli-local" });
process.env.HOST = "127.0.0.1"; process.env.AUTH_TOKEN = "fixture-only";
process.env.FILE_ROOTS = allowed;
process.env.CODEX_SESSIONS_DIR = path.join(root, "sessions");
process.env.CLOUDEX_STATE_DIR = path.join(root, "state");
process.env.CLOUDEX_AGENT_PROVIDER = "codex";
const { handle, errorResponse } = await import("../src/server.js");
const { config } = await import("../src/config.js");
const { CodexClient } = await import("../src/codex-client.js");
const { QwenProvider } = await import("../src/qwen-provider.js");
const { ClaudeProvider } = await import("../src/claude-provider.js");
async function request(route, { file, auth = true, previewRoot, body } = {}) {
  const req = Readable.from(body ? [JSON.stringify(body)] : []);
  req.method = body ? "POST" : "GET";
  req.headers = { authorization: auth ? "Bearer fixture-only" : "" };
  const response = new EventEmitter();
  response.writeHead = (code, headers) => { response.code = code; response.headers = headers; };
  response.end = data => { response.data = data?.toString(); };
  const url = new URL(route, "http://localhost");
  if (file) url.searchParams.set("path", file);
  if (previewRoot) url.searchParams.set("previewRoot", previewRoot);
  try { await handle(req, response, url); } catch (error) { errorResponse(response, error); }
  return response;
}
test("file preview verifies auth, canonical roots, HTML boundary and size", async () => {
  await fs.mkdir(path.join(allowed, "doc"), { recursive: true });
  await fs.writeFile(path.join(allowed, "doc", "文档 space.md"), "# Works");
  await fs.writeFile(path.join(allowed, "sibling.txt"), "sibling");
  await fs.writeFile(path.join(root, "secret.txt"), "secret");
  await fs.symlink(path.join(root, "secret.txt"), path.join(allowed, "escape.txt"));
  const get = (file, options) => request("/api/file", { file, ...options });
  assert.equal((await get(path.join(allowed, "doc", "文档 space.md"))).code, 200);
  assert.equal((await get(path.join(allowed, "doc", "文档 space.md"), { auth: false })).code, 401);
  const escape = await get(path.join(allowed, "escape.txt"));
  assert.equal(escape.code, 403); assert.ok(!escape.data.includes('"secret"'));
  assert.equal((await get(path.join(allowed, "sibling.txt"), { previewRoot: path.join(allowed, "doc") })).code, 403);
  const large = path.join(allowed, "large.bin"); const file = await fs.open(large, "w");
  await file.truncate(50 * 1024 * 1024 + 1); await file.close();
  assert.equal((await get(large)).code, 413);
});

test("listing, review, cwd and all providers reject links outside file roots before any write", async t => {
  const external = path.join(root, "external");
  const alias = path.join(allowed, "external-link");
  await fs.mkdir(external);
  await fs.writeFile(path.join(external, "outside.png"), "fixture");
  await fs.symlink(external, alias, "dir");
  const throughLink = path.join(alias, "outside.png");
  const unexpected = () => assert.fail("No provider should receive a request");
  const calls = [t.mock.method(CodexClient.prototype, "request", unexpected)];
  for (const provider of [QwenProvider, ClaudeProvider]) {
    for (const method of ["startThread", "sendMessage"]) calls.push(t.mock.method(provider.prototype, method, unexpected));
  }
  for (const route of ["/api/files", "/api/review"]) {
    const result = await request(route, { file: alias });
    assert.equal(result.code, 403);
    assert.doesNotMatch(result.data, /outside\.png/);
  }
  const previous = config.providers;
  t.after(() => { config.providers = previous; });
  for (const provider of ["codex", "qwen", "claude"]) {
    config.providers = [provider];
    assert.equal((await request("/api/threads", { body: { prompt: "test", cwd: alias } })).code, 403);
    for (const file of [throughLink, path.join(external, "outside.png")]) {
      const files = [{ path: file }];
      assert.equal((await request("/api/threads", { body: { prompt: "test", files } })).code, 403);
      assert.equal((await request("/api/threads/test/message", { body: { message: "test", files } })).code, 403);
    }
  }
  assert.ok(calls.every(call => call.mock.callCount() === 0));
});

test("links inside the configured root preserve access and submit the checked local target", async t => {
  const folder = path.join(allowed, "images");
  const alias = path.join(allowed, "gallery");
  await fs.mkdir(folder);
  await fs.writeFile(path.join(folder, "asset.png"), "fixture");
  await fs.symlink(folder, alias, "dir");
  const listing = await request("/api/files", { file: alias });
  assert.equal(listing.code, 200);
  const [entry] = JSON.parse(listing.data).entries;
  assert.equal(entry.name, "asset.png");
  assert.equal((await request("/api/file", { file: entry.path })).data, "fixture");
  const previous = config.providers;
  t.after(() => { config.providers = previous; });
  config.providers = ["qwen"];
  const start = t.mock.method(QwenProvider.prototype, "startThread", async () => ({ thread: { id: "fixture" } }));
  const files = [{ path: path.join(alias, "asset.png") }];
  assert.equal((await request("/api/threads", { body: { prompt: "test", cwd: alias, files } })).code, 201);
  const [options] = start.mock.calls[0].arguments;
  assert.equal(options.cwd, folder);
  assert.deepEqual(options.files, [{ type: "localImage", path: path.join(folder, "asset.png") }]);
});

test("registered projects still permit browsing without resolving every project's directory", async t => {
  const previous = config.providers;
  t.after(() => { config.providers = previous; });
  config.providers = ["qwen"];
  const projects = Array.from({ length: 300 }, (_, i) => ({ id: "id-" + i, cwd: path.resolve("/fixture-project-" + i) }));
  const project = projects.at(-1).cwd;
  const fixture = path.join(root, "registered");
  await fs.mkdir(path.join(fixture, "sub"), { recursive: true });
  await fs.writeFile(path.join(fixture, "sub", "readme.txt"), "project file");
  t.mock.method(QwenProvider.prototype, "listThreads", async () => projects);
  t.mock.method(QwenProvider.prototype, "startThread", async () => ({ thread: { id: "test" } }));
  // Simulate a project root alias without creating a directory outside this fixture.
  const realpath = t.mock.method(fs, "realpath", async file => {
    if (file !== project && !file.startsWith(project + path.sep)) throw new Error("unrelated project");
    return path.join(fixture, path.relative(project, file));
  });
  const sub = path.join(project, "sub");
  assert.equal((await request("/api/file", { file: path.join(sub, "readme.txt") })).data, "project file");
  assert.equal(realpath.mock.callCount(), 2);
  assert.equal((await request("/api/threads", { body: { prompt: "test", cwd: project } })).code, 201);
  assert.equal((await request("/api/threads", { body: { prompt: "test", cwd: sub } })).code, 403);
});
