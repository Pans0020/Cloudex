import { test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const script = fileURLToPath(new URL("../../../install-cloudex.sh", import.meta.url));
const repo = "https://github.com/Pans0020/Cloudex.git";

test("installer upgrades old shallow checkouts without replacing user edits or running services",
  { skip: process.platform === "win32" }, t => {
    const home = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "cloudex-install-")));
    fs.symlinkSync(process.execPath, path.join(home, "node"));
    t.after(() => fs.rmSync(home, { recursive: true, force: true }));
    const upstream = path.join(home, "source"), install = path.join(home, "local install");
    const env = {
      HOME: home, PATH: [home, path.dirname(process.execPath), "/usr/bin", "/bin"].join(":"),
      npm_config_offline: "true", GIT_CONFIG_NOSYSTEM: "1", GIT_CONFIG_COUNT: "1", GIT_CONFIG_KEY_0: "url.file://" + upstream + ".insteadOf",
      GIT_CONFIG_VALUE_0: repo, GIT_ALLOW_PROTOCOL: "file",
      CLOUDEX_PUBLIC_URL: "https://example.invalid", CLOUDEX_INSTALL_DIR: install, AUTH_TOKEN: "fixture",
      CODEX_CLI_PATH: path.join(home, "unavailable-desktop-cli"),
    };
    const git = (cwd, ...args) => execFileSync("git", ["-c", "user.name=Test", "-c", "user.email=test@example.invalid",
      ...args], { cwd, env, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }).trim();
    const run = (...args) => spawnSync("bash", [script, ...args], { env, encoding: "utf8", timeout: 15000 });
    for (const [name, command] of Object.entries({
      codex: "echo fixture", npm: "exit 0", curl: 'test -f "$CLOUDEX_STATE_DIR/test-running"',
    })) fs.writeFileSync(path.join(home, name), "#!/bin/sh\n" + command + "\n", { mode: 0o700 });

    assert.equal(run("--check").status, 0);
    assert.equal(fs.existsSync(install), false);
    assert.equal(run("--typo").status, 64);
    fs.mkdirSync(path.join(upstream, "apps/server/bin"), { recursive: true });
    fs.writeFileSync(path.join(upstream, ".gitignore"), ".cloudex-state/\n");
    fs.writeFileSync(path.join(upstream, "apps/server/bin/cloudex.js"),
      'if (process.argv[2] === "serve") require("fs").writeFileSync(".cloudex-state/test-running", process.env.FILE_ROOTS);\n');
    git(upstream, "init", "-b", "fix/codex-session-history");
    git(upstream, "add", ".");
    git(upstream, "commit", "-m", "old installer");
    git(home, "clone", "--depth", "1", "--single-branch", repo, install);
    git(upstream, "checkout", "-b", "main");
    const publish = value => {
      fs.writeFileSync(path.join(upstream, "version"), value);
      git(upstream, "add", "version");
      git(upstream, "commit", "-m", value);
    };
    publish("current");
    const running = path.join(install, ".cloudex-state/test-running");
    const first = run("--update");
    assert.equal(first.status, 0, first.stderr);
    assert.equal(git(install, "branch", "--show-current"), "main");
    assert.equal(fs.readFileSync(running, "utf8"), fs.realpathSync(install));
    publish("next");
    assert.equal(run("--update").status, 1);
    fs.unlinkSync(running);
    const pid = path.join(install, ".cloudex-state/server.pid");
    fs.writeFileSync(pid, JSON.stringify({ pid: process.pid }));
    assert.equal(run("--update").status, 1);
    fs.unlinkSync(pid);
    const file = path.join(install, "version");
    fs.writeFileSync(file, "my work");
    assert.equal(run("--update").status, 1);
    assert.equal(fs.readFileSync(file, "utf8"), "my work");
    fs.writeFileSync(file, "current");
    env.FILE_ROOTS = home;
    const second = run("--update");
    assert.equal(second.status, 0, second.stderr);
    assert.equal(fs.readFileSync(file, "utf8"), "next");
    assert.equal(fs.readFileSync(running, "utf8"), home);
  });
