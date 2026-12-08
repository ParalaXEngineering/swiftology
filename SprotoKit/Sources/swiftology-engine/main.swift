// swiftology-engine: one backup job, headless (architecture section 11).
import Foundation
import SwiftologyEngine
import os
import SprotoKit

let usage = """
    usage: swiftology-engine run <config.json> [--yes] [--state-dir DIR] [--allow-any-view]
           swiftology-engine scan <config.json> [--state-dir DIR]       what the planner would do; no network
           swiftology-engine compare <config.json> [--allow-any-view]   only on Mac / only on NAS / different
      run and compare refuse anything but a folder inside the developer sandbox unless --allow-any-view is given:
      SWIFTOLOGY_TEST_VIEW and SWIFTOLOGY_TEST_FOLDER (default view 4, /test).
      --yes applies the start plan only; a later plan that needs a confirmation stops the run (exit 2).
      State (state.sqlite, journal.jsonl): ~/Library/Application Support/Swiftology/jobs/<id>/, or --state-dir.
      Session: Keychain item 'swiftology-dev' (python3 tools/sproto.py login).
    """

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

var args = Array(CommandLine.arguments.dropFirst())
@MainActor func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i)
    return true
}
@MainActor func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name) else { return nil }
    guard i + 1 < args.count else { fail("\(name) needs a value") }
    defer { args.removeSubrange(i...i + 1) }
    return args[i + 1]
}

let yes = flag("--yes"), anyView = flag("--allow-any-view")
let stateDirArg = option("--state-dir")
guard args.count == 2, ["run", "scan", "compare"].contains(args[0]) else { fail(usage, code: 64) }
let command = args[0]

let job: JobConfig
do {
    job = try JSONDecoder().decode(JobConfig.self, from: Data(contentsOf: URL(fileURLWithPath: args[1])))
} catch {
    fail("cannot read \(args[1]): \(error)")
}
let stateDir = stateDirArg.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
    ?? job.defaultStateDir
var isDir: ObjCBool = false
guard FileManager.default.fileExists(atPath: job.localRoot.path, isDirectory: &isDir), isDir.boolValue else {
    fail("localRoot is not a folder: \(job.localRoot.path)")
}

if command != "scan" {
    if !job.isTestSandbox {
        guard anyView else {
            fail("refusing view \(job.viewId) \(job.remoteRoot): only a folder inside view \(DevSandbox.view) "
                + "\(DevSandbox.folder)/ is allowed (SWIFTOLOGY_TEST_VIEW, SWIFTOLOGY_TEST_FOLDER). "
                + "Pass --allow-any-view to write to live data.")
        }
        print("WARNING: --allow-any-view: writing to view \(job.viewId) \(job.remoteRoot), which may be live data.")
    }
}

@Sendable func printPlan(_ plan: Plan) {
    for a in plan.actions {
        switch a {
        case .rename(let from, let to): print("  rename  \(from.path) -> \(to.relPath)")
        case .exclude(_, let reason): print("  exclude \(a.path) (\(reason))")
        default: print("  \(a.name.padding(toLength: 7, withPad: " ", startingAt: 0)) \(a.path)")
        }
    }
    print(plan.summary)
    if plan.needsConfirmation { print("needs a confirmation (\(plan.reason ?? "threshold \(plan.threshold)")): run needs --yes") }
}

// Ctrl-C cancels the work, which stops after the current request.
signal(SIGINT, SIG_IGN)
let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())

let work = Task { [job, yes, command, stateDir] in
    switch command {
    case "scan":
        let db = try StateDB(url: stateDir.appendingPathComponent("state.sqlite"))
        let scanner = Scanner(root: job.localRoot, exclusions: Exclusions(job: job))
        printPlan(plan(local: try scanner.scan(), base: try db.all(), threshold: job.deletionThreshold) {
            try? md4(fileURL: job.localRoot.appendingPathComponent($0))
        })

    case "compare":
        let remote = DriveRemote(session: try loadKeychainSession(), viewId: job.viewId, remoteRoot: job.remoteRoot)
        let c = try await compare(job: job, remote: remote)
        for (title, paths) in [("only on Mac", c.onlyOnMac), ("only on NAS", c.onlyOnNAS), ("different", c.different)] {
            print("\(title): \(paths.count)")
            for p in paths { print("  \(p)") }
        }
        print("matched: \(c.matched.count)")

    default:  // run
        let db = try StateDB(url: stateDir.appendingPathComponent("state.sqlite"))
        let remote = DriveRemote(session: try loadKeychainSession(), viewId: job.viewId, remoteRoot: job.remoteRoot)
        // --yes covers the plan printed at start, never a mass deletion or a replaced folder hours later.
        let yesLeft = OSAllocatedUnfairLock(initialState: yes)
        let runner = JobRunner(job: job, db: db, remote: remote, journal: stateDir.appendingPathComponent("journal.jsonl"),
                               confirm: { plan in
                                   printPlan(plan)
                                   if yesLeft.withLock({ y in defer { y = false }; return y }) { return true }
                                   fail("not confirmed: rerun with --yes to apply it", code: 2)
                               })
        let printer = Task {
            var last: JobStatus.State?
            var lastPhase: JobStatus.Phase?
            for await s in runner.statusUpdates where s.state != last || (s.state == .scanning && s.phase != lastPhase) {
                last = s.state
                lastPhase = s.phase
                if s.state == .idle { yesLeft.withLock { $0 = false } }  // the start plan is done
                print("[\(Date().ISO8601Format())] \(s.state.rawValue) phase=\(s.phase.rawValue) queued=\(s.queued) done=\(s.bytesDone)B "
                    + "issues=\(s.issues.values.reduce(0, +))")
            }
        }
        print("watching \(job.localRoot.path) -> view \(job.viewId) \(job.remoteRoot); Ctrl-C to stop")
        await runner.start()
        printer.cancel()
    }
}
sigint.setEventHandler {
    if work.isCancelled { exit(130) }  // second Ctrl-C: do not wait for the current request
    print("\nstopping after the current request (Ctrl-C again to quit now)")
    work.cancel()
}
sigint.resume()

do {
    try await work.value
} catch is CancellationError {
} catch {
    fail("error: \(error)")
}
