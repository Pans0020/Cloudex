// Apple Silicon + Xcode with the iOS 27 simulator. Run from the repository root:
// node docs/bugfix/probes/ios-timeline.mjs [commit]
// For live list timings, start node apps/server/test/preview-fixture.js separately,
// then run node docs/bugfix/probes/ios-timeline.mjs HEAD --live without UI tests.
// Add --compare to cycle through 20, 8, 2 and 0 ms coalescing windows.
// Only the temporary archive gets a synthetic startup. No paired device or model is used.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { setTimeout as delay } from "node:timers/promises";

const run = (command, ...args) => execFileSync(command, args, { encoding: "utf8" }).trim();
const sim = (...args) => run("xcrun", "simctl", ...args);
const args = process.argv.slice(2);
const revision = run("git", "rev-parse", "--verify", "--end-of-options", (args.find(arg => !arg.startsWith("-")) || "HEAD") + "^{commit}");
const compare = args.includes("--compare");
const live = compare || args.includes("--live");
const windows = [20, 8, 2, 0];
const fixture = "http://127.0.0.1:18089/fixture-control";
const control = options => fetch(fixture, { ...options, redirect: "error", signal: AbortSignal.timeout(5000) });
if (live) {
  const status = await (await control()).json();
  assert(Array.isArray(status.items) && Number.isInteger(status.forbiddenRequests), "Expected the isolated preview fixture");
}
const root = fs.mkdtempSync(path.join(os.tmpdir(), "cloudex-timeline-"));
const project = path.join(root, "apps/ios-native");
const bundle = "com.cloudex.rowbench";
const entry = String.raw`
    func start() async {
        guard !started else { return }
        started = true
        let total = 1924
        let commands = [
            "npm test -- --filter page",
            "/bin/zsh -lc 'rg -n \"activeThread\" CloudexNative/AppViewModel.swift'",
            "cat Sources/Cloudex/State.swift Tests/ThreadTests.swift",
            "git diff --stat", "sed -n '22,54p' apps/ios-native/CloudexNative/Models.swift",
            "swift test --filter RecoveryTests", "grep session file.log", "ls docs/design"
        ]
        let items: [[String: Any]] = (0..<total).map { i in
            ["type": "commandExecution", "id": "step-\(i)", "command": commands[i % commands.count] + " \(i)",
             "status": "completed", "activity": i % 2 == 0 ? "ran" : "explored"]
        }
        let data = try! JSONSerialization.data(withJSONObject: ["thread": ["id": "bench"],
            "turns": [["id": "t", "status": "inProgress", "items": items]]])
        let page = try! JSONDecoder().decode(ThreadDetail.self, from: data)
        let cold = CACurrentMediaTime()
        detail = page
        let initial = (CACurrentMediaTime() - cold) * 1000
        var samples: [Double] = [], publications: [Double] = []
        for i in 0..<15 {
            beginLiveMessage(id: "reply", turnID: "t", text: "试验 \(i)")
            let start = CACurrentMediaTime()
            let rows = buildMessages()
            let elapsed = (CACurrentMediaTime() - start) * 1000
            precondition(rows.count == total + 1 && rows.last?.text == "试验 \(i)")
            precondition((0..<total).allSatisfy { rows[$0].id == "step-\($0)" && !rows[$0].text.isEmpty })
            // Measure a full refresh independently. This bypasses the deliberate
            // 60 ms stream timer, but includes preparing and publishing the reply.
            let publish = CACurrentMediaTime()
            rebuildRenderedMessages(invalidateInFlight: false)
            await renderPreparationTask?.value
            let publication = (CACurrentMediaTime() - publish) * 1000
            precondition(renderedMessages.count == rows.count && renderedMessages.last?.markdown != nil)
            precondition(renderedMessages.last?.text == "试验 \(i)")
            if i >= 2 { samples.append(elapsed); publications.append(publication) }
        }
        var idle: [Double] = []
        for i in 0..<5 {
            try? await Task.sleep(for: .milliseconds(140))
            let start = CACurrentMediaTime()
            beginLiveMessage(id: "reply", turnID: "t", text: "恢复 **\(i)**")
            await renderedMessagesRebuildTask?.value
            await renderPreparationTask?.value
            idle.append((CACurrentMediaTime() - start) * 1000)
            precondition(renderedMessages.last?.text == "恢复 **\(i)**" && renderedMessages.last?.markdown != nil)
        }
        let result: [String: Any] = ["rows": total, "initialMs": initial, "updatesMs": samples,
                                      "publicationsMs": publications, "idleMs": idle]
        let url = URL.documentsDirectory.appendingPathComponent("rows.json")
        try! JSONSerialization.data(withJSONObject: result).write(to: url, options: .atomic)
    }

`;

function edit(file, transform) {
  const location = path.join(project, "CloudexNative", file);
  const contents = fs.readFileSync(location, "utf8");
  const updated = transform(contents);
  assert(contents !== updated, "Unexpected layout in " + file);
  fs.writeFileSync(location, updated);
}

let device;
try {
  const tar = path.join(root, "ios.tar");
  run("git", "archive", "-o", tar, revision, "--", "apps/ios-native");
  run("tar", "xf", tar, "-C", root);
  if (live) {
    const source = fs.readFileSync(new URL("./ios-live.swift", import.meta.url), "utf8");
    if (compare) {
      edit("AppViewModel.swift", text => text.replace(
        /Duration\.milliseconds\(\d+\)(?=, now\.duration\(to: (?:self\.)?nextEventRead \?\? now\)\))/,
        'Duration.milliseconds(UserDefaults.standard.integer(forKey: "ProbeDelay"))'));
    }
    const hooks = [
      [/^    private func reloadAfterEvent\(_ threadID: String,[^\n{]*\{$/gm, "willRefresh"],
      [/^        let read = Task \{ try await latestThreadPage\(threadID\) \}$/gm, "willRead"],
    ];
    for (const [marker, method] of hooks) {
      edit("AppViewModel.swift", text => {
        assert.equal(text.match(marker)?.length, 1, "Expected a single " + method + " instrumentation point");
        const call = "        LiveListProbe." + method + "(threadID)";
        return text.replace(marker, line => method === "willRefresh" ? line + "\n" + call : call + "\n" + line);
      });
    }
    edit("AppViewModel.swift", text => text + "\n" + source);
    edit("CloudexNativeApp.swift", text => text.replace("CloudexRootView(viewModel: viewModel)", "LiveListProbe(parent: viewModel)"));
    edit("NativeChatList.swift", text => text.replace("            reportLatestVisibility()\n        }\n\n        func scrollViewWillBeginDragging",
      `            if view.window != nil {
                LiveListProbe.settled(view.indexPathsForVisibleItems.compactMap { ordered[$0.item] as? ChatMessage })
            }
            reportLatestVisibility()
        }

        func scrollViewWillBeginDragging`));
  } else {
    edit("AppViewModel.swift", text => text.replace(/    func start\(\) async \{[\s\S]*?(?=    func startReadOnlyViewer)/, () => entry));
  }
  edit("CloudexNativeApp.swift", text => text.replace("Self.notifications.configure()", ""));
  execFileSync("xcodebuild", ["-quiet", "-project", "CloudexNative.xcodeproj", "-scheme", "CloudexNative",
    "-configuration", "Release", "-destination", "generic/platform=iOS Simulator", "-derivedDataPath", path.join(root, "build"),
    "-jobs", "2", "ARCHS=arm64", "CLOUDEX_BUNDLE_PREFIX=" + bundle, "build"], { cwd: project, stdio: "inherit" });
  device = sim("create", "Cloudex timeline probe", "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro",
    "com.apple.CoreSimulator.SimRuntime.iOS-27-0");
  sim("bootstatus", device, "-b");
  sim("install", device, path.join(root, "build/Build/Products/Release-iphonesimulator/CloudexNative.app"));
  const report = path.join(sim("get_app_container", device, bundle, "data"), "Documents/rows.json");
  const results = [];
  // Rotate the first window on every pass to spread launch and host load across settings.
  const launches = compare ? windows.length * 9 : live ? 9 : 3;
  for (let i = 0; i < launches; i++) {
    const window = windows[(i + Math.floor(i / windows.length)) % windows.length];
    if (live) {
      const reset = await control({ method: "POST", body: JSON.stringify({ history: "reset" }) });
      assert.equal(reset.status, 200);
      await reset.json();
    }
    sim("launch", "--terminate-running-process", device, bundle, "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
      ...(compare ? ["-ProbeDelay", String(window)] : []));
    for (let j = 0; j < 180 && !fs.existsSync(report); j++) await delay(250);
    const values = JSON.parse(fs.readFileSync(report, "utf8"));
    fs.unlinkSync(report);
    if (live) {
      sim("terminate", device, bundle);
      assert(!values.error, JSON.stringify(values));
      for (const event of ["complete", "lateCommand", "restart"]) {
        const stages = ["ToNoticeMs", "BeforeReadMs", "ReadToListMs"].map(suffix => values[event + suffix]);
        assert(stages.every(value => value >= 0));
        assert(Number.isInteger(values[event + "Reads"]) && values[event + "Reads"] > 0);
        assert(Math.abs(stages.reduce((a, b) => a + b) - values[event + "Ms"]) < 0.001);
      }
      results.push(compare ? { window, ...values } : values);
      continue;
    }
    const { rows, initialMs, updatesMs, publicationsMs, idleMs } = values;
    assert.equal(updatesMs.length, 13);
    assert.equal(publicationsMs.length, 13);
    assert.equal(idleMs.length, 5);
    const median = data => data.toSorted((a, b) => a - b)[Math.floor(data.length / 2)];
    results.push({ rows, initialMs, updateMedianMs: median(updatesMs), publicationMedianMs: median(publicationsMs),
      idleMedianMs: median(idleMs) });
  }
  if (compare) {
    for (const window of windows) {
      const group = results.filter(r => r.window === window);
      for (const event of ["complete", "lateCommand", "restart"]) {
        const times = group.map(r => r[event + "Ms"]).sort((a, b) => a - b);
        const reads = group.reduce((sum, r) => sum + r[event + "Reads"], 0);
        console.log(window, event, { reads, samples: times.length, medianMs: times[Math.floor(times.length / 2)], maxMs: times.at(-1) });
      }
    }
  }
  console.log(JSON.stringify({ revision, live, results }));
} finally {
  if (device) sim("delete", device);
  fs.rmSync(root, { recursive: true, force: true });
}
