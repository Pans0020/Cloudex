import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

test("device check separates pairing from install selection across Xcode versions",
  { skip: process.platform === "win32" }, t => {
    const script = fileURLToPath(new URL("../../../scripts/ios-device.sh", import.meta.url));
    const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "cloudex-device-"));
    t.after(() => fs.rmSync(tmp, { recursive: true, force: true }));
    // The only PATH is this directory. Never query the host's Xcode or keychain.
    fs.symlinkSync(process.execPath, path.join(tmp, "node"));
    for (const name of ["dirname", "mktemp", "rm", "tail"]) {
      fs.symlinkSync(fs.existsSync("/bin/" + name) ? "/bin/" + name : "/usr/bin/" + name, path.join(tmp, name));
    }
    for (const [name, body] of Object.entries({
      xcrun: 'test "$*" = "devicectl list devices --json-output $5" && printf "%s" "$FIXTURE" > "$5"',
      security: 'echo "private-identity"; echo "1 valid identities found"',
      git: "exit 0",
      // Stop before any build, after checking which destination was chosen.
      xcodebuild: 'if [ "$1" = "-version" ]; then exit 0; fi\n[ "$8" = "platform=iOS,id=$EXPECTED" ] && exit 77\nexit 78',
    })) fs.writeFileSync(path.join(tmp, name), "#!/bin/sh\n" + body + "\n", { mode: 0o700 });

    function run(devices, args, status, expected = "") {
      const result = spawnSync("/bin/bash", [script, ...args], { encoding: "utf8", timeout: 5000,
        env: { PATH: tmp, TMPDIR: tmp, FIXTURE: JSON.stringify({ result: { devices } }), EXPECTED: expected } });
      assert.equal(result.status, status, result.stderr);
      assert.doesNotMatch(result.stdout + result.stderr, /private-/);
      return result.stdout + result.stderr;
    }
    const hardware = { platform: "iOS", reality: "physical", udid: "private-udid" };
    const connection = { pairingState: "paired", state: "available" };
    const phone = { identifier: "private-id", properties: { hardware, connection } };
    const offline = { ...phone, properties: { hardware, connection: { ...connection, state: "unavailable", tunnelState: "connected" } } };
    const legacy = { identifier: "private-legacy", hardwareProperties: { platform: "iOS" },
      connectionProperties: { pairingState: "paired", tunnelState: "disconnected" } };
    const simulator = { properties: { hardware: { ...hardware, reality: "simulated" }, connection } };
    const unpaired = { properties: { hardware, connection: { ...connection, pairingState: "unpaired" } } };
    for (const [devices, paired, selectable] of [
      [[], 0, 0], [[simulator, unpaired], 0, 0], [[phone], 1, 1], [[offline], 1, 0], [[legacy, offline], 2, 1],
    ]) {
      const report = run(devices, ["--check"], 0);
      assert.ok(report.includes(`Paired physical iOS devices visible to Xcode: ${paired}`));
      assert.ok(report.includes(`Selectable for installation: ${selectable}`));
      assert.ok(report.includes(`Paired but unavailable: ${paired - selectable}`));
      assert.equal(report.includes("Connect and unlock"), paired > selectable);
    }
    assert.match(run([], ["--install"], 1), /No matching paired device/);
    assert.match(run([legacy, offline], ["--install", phone.identifier], 1), /Paired device unavailable/);
    assert.match(run([legacy, phone], ["--install"], 1), /Multiple devices/);
    run([legacy, offline], ["--install"], 77, legacy.identifier);
    run([legacy, phone], ["--install", phone.identifier], 77, hardware.udid);
    run([legacy, phone], ["--install", hardware.udid], 77, hardware.udid);
  });
