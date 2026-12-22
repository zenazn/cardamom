import CardamomCore
import Foundation

// Developer/test tool. Folder destinations only (Apple Photos needs the app bundle).
//
//   cardamom-cli scan <card>
//   cardamom-cli plan <card> <config.json>
//   cardamom-cli import <card> <config.json> [--limit N]
//
// The config is the same JSON the app stores; the first source is used.

func fail(_ s: String) -> Never { FileHandle.standardError.write((s + "\n").data(using: .utf8)!); exit(1) }

let args = Array(CommandLine.arguments.dropFirst())
guard args.count >= 2 else { fail("usage: cardamom-cli scan|plan|import <card> [config.json] [--limit N]") }
let card = URL(fileURLWithPath: args[1], isDirectory: true)

let t0 = Date()
let files = Scanner.scan(card: card)
print("Scanned \(files.count) files in \(String(format: "%.2f", Date().timeIntervalSince(t0)))s")
for kind in FileKind.allCases {
    let fs = files.filter { $0.kind == kind }
    if !fs.isEmpty { print("  \(kind.label): \(fs.count) files, \(formatBytes(fs.reduce(0) { $0 + $1.size }))") }
}
print("Camera: \(Scanner.cameraModel(card: card, files: files) ?? "unknown")")
if args[0] == "scan" { exit(0) }

guard args.count >= 3 else { fail("config path required") }
let config = ConfigStore(url: URL(fileURLWithPath: args[2])).load()
guard let source = config.sources.first else { fail("no source in config") }

let ledger: Ledger?
if args[0] == "import" {
    ledger = try Ledger(card: card, create: true)
} else {
    ledger = Ledger.exists(onCard: card) ? try Ledger(card: card, create: false) : nil
}

let t1 = Date()
var plans = Planner(card: card, source: source, ledger: ledger, confirmed: config.confirmed).plan(files: files, photos: nil)
print("Planned in \(String(format: "%.2f", Date().timeIntervalSince(t1)))s")
for p in plans {
    print("• \(p.dest.name): \(p.matching) matching, \(p.done) in ledger, \(p.foundPresent.count) found in place, "
          + "\(p.todo.count) to copy (\(formatBytes(p.todoBytes)))" + (p.unavailable.map { " — \($0)" } ?? ""))
    for item in p.todo.prefix(3) { print("    \(item.file.relPath) → \(item.relDir)/") }
}
if args[0] == "plan" { exit(0) }

if let i = args.firstIndex(of: "--limit"), i + 1 < args.count, let n = Int(args[i + 1]) {
    plans = plans.map { var p = $0; p.todo = Array(p.todo.prefix(n)); return p }
}

let progress = ImportProgress()
let t2 = Date()
Engine.run(card: card, plans: plans, ledger: ledger!, photos: nil, progress: progress)
let secs = Date().timeIntervalSince(t2)
for p in plans {
    let s = progress.snapshot()[p.dest.id] ?? DestProgress()
    print("✓ \(p.dest.name): \(s.copied) copied, \(formatBytes(s.doneBytes)), \(s.failures.count) failed, state \(s.state)"
          + (s.note.map { " — \($0)" } ?? ""))
    for f in s.failures.prefix(5) { print("    ✗ \(f.file): \(f.error)") }
}
print("Took \(String(format: "%.1f", secs))s")
