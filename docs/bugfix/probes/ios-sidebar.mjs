// Run from the repository root on macOS with Swift installed.
// Only the three-row selection is timed, separately from decoding and rendering.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const source = file => fs.readFileSync("apps/ios-native/CloudexNative/" + file + ".swift", "utf8");
const models = source("Models");
const sidebar = source("SidebarView");
function extract(text, from, to) {
  const start = text.indexOf(from);
  const end = text.indexOf(to, start + 1);
  assert.ok(start >= 0 && end > start, "Source structure changed at " + from);
  return text.slice(start, end);
}

const code = [
  "import Foundation", "func cloudexLocalized(_ key: String) -> String { key }",
  extract(models, "enum AgentProvider:", "struct HealthResponse:"),
  extract(models, "struct CloudexProject:", "struct ThreadDetail:"),
  "extension CloudexThread {", extract(models, "    var isCodexMain:", "    var resumeCommand:"), "}",
  extract(source("ThreadReadStates"), "struct ThreadReadState:", "@MainActor"),
  extract(sidebar, "private enum ConversationFilter:", "struct CloudexRootView:"),
  extract(sidebar, "private struct DirectoryConversation:", "private struct DirectoryAction:"),
  extract(sidebar, "    private func recentConversations(", "    private func recentHeading("),
  String.raw`
private func sortedRecent(in projects: [CloudexProject], activity: DirectoryActivity) -> [DirectoryConversation] {
    projects.flatMap { project in
        project.threads.map { DirectoryConversation(project: project, thread: $0) }
    }.sorted { lhs, rhs in
        let left = lhs.thread, right = rhs.thread
        if activity.pending.contains(left.id) != activity.pending.contains(right.id) { return activity.pending.contains(left.id) }
        if activity.running.contains(left.id) != activity.running.contains(right.id) { return activity.running.contains(left.id) }
        return (left.updatedAt ?? 0) > (right.updatedAt ?? 0)
    }
}

struct Seed: RandomNumberGenerator {
    var value: UInt64 = 180
    mutating func next() -> UInt64 {
        value = value &* 6364136223846793005 &+ 1442695040888963407
        return value
    }
}
var seed = Seed()
func random(_ max: Int) -> Int { Int.random(in: 0..<max, using: &seed) }
func corpus(projects: Int, count: Int, ties: Bool) -> [CloudexProject] {
    (0..<projects).map { idx in
        let cwd = "/fixture/\(idx)"
        var threads = [CloudexThread]()
        for j in 0..<(ties ? random(count) : count) {
            let id = "0199d200-b9c0-75ee-b4f4-\(idx)-\(j)"
            let kind = random(ties ? 6 : 90)
            let flags = kind == 0 ? ["waitingOnApproval"] : []
            let status = ThreadStatus(type: kind <= 1 ? "active" : "idle", activeFlags: flags)
            let time: Double? = ties && random(5) == 0 ? nil : Double(random(ties ? 4 : 360000))
            threads.append(CloudexThread(id:id, name:"Example Title \(idx)-\(j)", preview:"fixture conversation",
                cwd:cwd, status:status, model:"gpt",createdAt:0,updatedAt:time,usage:nil,provider:"codex"))
        }
        if !ties { threads.sort { ($0.updatedAt ?? 0) > ($1.updatedAt ?? 0) } }
        return CloudexProject(id:"\(idx)", name:"fixture",cwd:cwd,threads:threads,updatedAt:nil)
    }
}
for _ in 0..<1000 {
    let all = corpus(projects: random(9),count: 25,ties: true)
    let unseen = Set(all.flatMap(\.threads).enumerated().compactMap { $0.offset % 4 == 0 ? $0.element.id : nil })
    let marker = ThreadReadState(revision: "r1", firstUnread: .init(type: .threadStart, turnId: nil))
    var states = Dictionary(uniqueKeysWithValues: unseen.map { ($0, marker) })
    states["not-in-directory"] = marker
    let status = DirectoryActivity(projects: all, requests: [], draftIDs: nil, states: states)
    precondition(status.unread == unseen && status.hasReadStates == !unseen.isEmpty)
    let sorted = sortedRecent(in: all,activity:status)
    precondition(recentConversations(in:all,activity:status,expanded:true).map(\.id) == sorted.map(\.id))
    precondition(recentConversations(in:all,activity:status,expanded:false).map(\.id) == sorted.prefix(3).map(\.id))
}
print("1000 corpora, including empty inputs, nil and tied times, unread and mixed states: collapsed + expanded stable ordering passed")
for size in [50,500,5000] {
    let all = corpus(projects:10, count:size/10, ties:false)
    let status = DirectoryActivity(projects: all, requests: [], draftIDs: nil, states: [:])
    let iterations = max(10, 10000 / size)
    var checksum = 0
    func time(_ action: () -> ArraySlice<DirectoryConversation>) -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<iterations { checksum += action().first!.id.utf8.count }
        return Double(DispatchTime.now().uptimeNanoseconds-start)/Double(iterations)/1e6
    }
    var before:[Double] = [], after:[Double] = []
    for _ in 0..<5 {
        before.append(time { sortedRecent(in:all,activity:status).prefix(3) })
        after.append(time { recentConversations(in:all,activity:status,expanded:false).prefix(3) })
    }
    print(size, "roots, median of 5 batches of",iterations, String(format:"%.4f ms sorted -> %.4f ms bounded; %.2fx",before.sorted()[2],after.sorted()[2],before.sorted()[2]/after.sorted()[2]),checksum)
}`,
].join("\n");

const work = fs.mkdtempSync(path.join(os.tmpdir(), "cloudex-sidebar-"));
try {
  fs.writeFileSync(path.join(work, "check.swift"), code);
  execFileSync("swiftc", ["-O", "check.swift", "-o", "check"], { cwd: work, stdio: "inherit" });
  execFileSync("./check", [], { cwd: work, stdio: "inherit" });
} finally {
  fs.rmSync(work, { recursive: true, force: true });
}
