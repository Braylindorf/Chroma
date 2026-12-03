// Chroma performance gate: collects BENCH lines into a results JSON, compares a result against the
// baseline and budgets, and updates the baseline. Driven by scripts/bench.sh; see Benchmarks/README.md.
//
//   bench-report collect <log-dir> <out.json> [--sha S] [--branch B] [--repeats N] [--note K=V]...
//   bench-report compare <results.json> --baseline <b.json> --budgets <g.json> [--markdown out.md] [--failing out.txt]
//   bench-report baseline <results.json> <baseline.json>     (merges the configs in results into the baseline)
//
// Exit status: 0 = pass, 1 = budget breach / regression / missing metric, 2 = usage or input error.
import Foundation

// MARK: - JSON helpers

typealias JSON = [String: Any]

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("bench-report: \(message)\n".utf8))
    exit(2)
}

func readJSON(_ path: String) -> JSON {
    guard let data = FileManager.default.contents(atPath: path) else { fail("cannot read \(path)") }
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? JSON else { fail("\(path) is not a JSON object") }
    return obj
}

func writeJSON(_ obj: JSON, _ path: String) {
    guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) else {
        fail("cannot encode JSON for \(path)")
    }
    var text = String(decoding: data, as: UTF8.self)
    text += "\n"
    do { try text.write(toFile: path, atomically: true, encoding: .utf8) } catch { fail("cannot write \(path): \(error)") }
}

func number(_ any: Any?) -> Double? {
    if let d = any as? Double { return d }
    if let i = any as? Int { return Double(i) }
    if let n = any as? NSNumber { return n.doubleValue }
    return nil
}

/// Both 16-bit representations use the same absolute budgets.
func benchmarkCaps(_ config: String, in caps: [String: [String: JSON]]) -> [String: JSON] {
    if let match = caps[config] { return match }
    if config.hasSuffix("/rgba16f") { return caps[String(config.dropLast("rgba16f".count)) + "rgba16u"] ?? [:] }
    return [:]
}

func median(_ values: [Double]) -> Double {
    let s = values.sorted()
    guard !s.isEmpty else { return 0 }
    return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
}

/// Rounds for storage so diffs of the JSON files stay readable.
func rounded(_ v: Double) -> Double { abs(v) < 10 ? (v * 1000).rounded() / 1000 : (v * 10).rounded() / 10 }

// MARK: - Machine

func sysctlString(_ name: String) -> String {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
    var buf = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return "unknown" }
    return String(cString: buf)
}

func sysctlInt(_ name: String) -> Int {
    var v: Int64 = 0
    var size = MemoryLayout<Int64>.size
    guard sysctlbyname(name, &v, &size, nil, 0) == 0 else { return 0 }
    return Int(v)
}

func machine() -> JSON {
    let os = ProcessInfo.processInfo.operatingSystemVersion
    return [
        "model": sysctlString("hw.model"),
        "chip": sysctlString("machdep.cpu.brand_string"),
        "memory_gb": sysctlInt("hw.memsize") / 1_073_741_824,
        "cpu_count": ProcessInfo.processInfo.processorCount,
        "macos": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion) (\(sysctlString("kern.osversion")))",
    ]
}

func machineLabel(_ m: JSON?) -> String {
    guard let m else { return "unknown machine" }
    return "\(m["model"] ?? "?") · \(m["chip"] ?? "?") · \(m["memory_gb"] ?? "?") GB · macOS \(m["macos"] ?? "?")"
}

// MARK: - Metric kinds

enum Kind { case time, memory, rate, percent, info }

func kind(of key: String) -> Kind {
    if key.hasSuffix("_per_s") { return .rate }
    if key.hasSuffix("_ms") || key.hasSuffix("_s") { return .time }
    if key.hasSuffix("_mb") { return .memory }
    if key.hasSuffix("_pct") { return .percent }
    return .info
}

func format(_ v: Double, _ key: String) -> String {
    let unit = key.hasSuffix("_pct") ? "%" : key.hasSuffix("_ms") ? " ms" : key.hasSuffix("_per_s") ? "/s" : key.hasSuffix("_s") ? " s" : key.hasSuffix("_mb") ? " MB" : ""
    let text = abs(v) >= 100 ? String(format: "%.0f", v) : abs(v) >= 10 ? String(format: "%.1f", v) : String(format: "%.2f", v)
    return text + unit
}

func benchEntries(in text: String) -> [(key: String, value: String)] {
    text.split(separator: "\n").compactMap { line in
        guard let range = line.range(of: "BENCH ") else { return nil }
        let kv = line[range.upperBound...].split(separator: "=", maxSplits: 1)
        guard kv.count == 2 else { return nil }
        return (kv[0].trimmingCharacters(in: .whitespaces), kv[1].trimmingCharacters(in: .whitespaces))
    }
}

// MARK: - collect

func collect(_ args: [String]) {
    guard args.count >= 2 else { fail("usage: collect <log-dir> <out.json> [options]") }
    let logDir = args[0], out = args[1]
    var meta: JSON = [:]
    var notes: JSON = [:]
    var i = 2
    while i < args.count {
        let flag = args[i]
        guard i + 1 < args.count else { fail("\(flag) needs a value") }
        let value = args[i + 1]
        switch flag {
        case "--sha": meta["git_sha"] = value
        case "--branch": meta["git_branch"] = value
        case "--repeats": meta["repeats"] = Int(value) ?? value
        case "--note":
            let parts = value.split(separator: "=", maxSplits: 1).map(String.init)
            notes[parts[0]] = parts.count > 1 ? parts[1] : ""
        default: fail("unknown option \(flag)")
        }
        i += 2
    }
    let fm = FileManager.default
    guard let files = try? fm.contentsOfDirectory(atPath: logDir) else { fail("cannot list \(logDir)") }
    // <size>-<format>-<run>.log → config "<size>/<format>"
    var runs: [String: [[String: Any]]] = [:]
    var order: [String: [String]] = [:]  // keys in the order the benchmark printed them
    for file in files.sorted() where file.hasSuffix(".log") {
        let parts = file.dropLast(4).split(separator: "-")
        guard parts.count >= 3 else { continue }
        let config = "\(parts[0])/\(parts[1])"
        guard let text = try? String(contentsOfFile: logDir + "/" + file, encoding: .utf8) else { continue }
        var metrics: [String: Any] = [:]
        for (key, value) in benchEntries(in: text) {
            metrics[key] = Double(value).map { $0 as Any } ?? value
            if !(order[config]?.contains(key) ?? false) { order[config, default: []].append(key) }
        }
        if !metrics.isEmpty { runs[config, default: []].append(metrics) }
    }
    guard !runs.isEmpty else { fail("no BENCH lines found in \(logDir)") }
    var results: JSON = [:]
    for (config, list) in runs {
        var metrics: JSON = [:], info: JSON = [:]
        let keys = Set(list.flatMap(\.keys))
        for key in keys {
            let numbers = list.compactMap { number($0[key]) }
            if let text = list.compactMap({ $0[key] as? String }).first {
                info[key] = text
            } else if kind(of: key) == .info {
                info[key] = rounded(numbers[0])
            } else {
                metrics[key] = rounded(median(numbers)) // median across the runs that reported it
            }
        }
        results[config] = [
            "metrics": metrics, "info": info, "run_count": list.count, "order": order[config] ?? [],
            "runs": list.map { run in run.compactMapValues { number($0).map(rounded) } },
        ]
    }
    var config = meta
    config["build"] = "swift test -c release -Xswiftc -enable-testing"
    if !notes.isEmpty { config["notes"] = notes }
    let iso = ISO8601DateFormatter()
    let doc: JSON = ["schema": 1, "date": iso.string(from: Date()), "machine": machine(), "config": config, "results": results]
    writeJSON(doc, out)
}

// MARK: - compare

enum Status: String {
    case ok = "ok"
    case improved = "improved"
    case new = "new"
    case known = "known failing"
    case fixed = "fixed: clear known_failing"
    case regressed = "REGRESSED"
    case overBudget = "OVER BUDGET"
    case missing = "MISSING"
    case info = ""

    var fails: Bool { self == .regressed || self == .overBudget || self == .missing }
    var icon: String {
        switch self {
        case .ok, .info: ""
        case .improved: "▼ "
        case .new: "• "
        case .known: "◦ "
        case .fixed: "★ "
        case .regressed, .overBudget, .missing: "✖ "
        }
    }
}

struct Row {
    let key: String
    let value: Double?
    let text: String?
    let base: Double?
    let cap: Double?
    let capIsMin: Bool
    let known: String?
    var status: Status
    var note = ""
}

struct Rules {
    let pct: [Kind: Double]
    let p95Pct: Double
    let minDelta: [String: Double]  // unit suffix → absolute floor
    let overrides: [String: JSON]
    let ignore: Set<String>

    init(_ budgets: JSON) {
        let r = budgets["regression"] as? JSON ?? [:]
        pct = [.time: number(r["time_pct"]) ?? 10, .memory: number(r["memory_pct"]) ?? 10, .rate: number(r["rate_pct"]) ?? 10,
               .percent: number(r["cpu_pct"]) ?? 25]
        p95Pct = number(r["p95_pct"]) ?? 25
        minDelta = ["ms": number(r["min_delta_ms"]) ?? 1, "s": number(r["min_delta_s"]) ?? 0.05,
                    "mb": number(r["min_delta_mb"]) ?? 32, "per_s": 0, "pct": number(r["min_delta_cpu_pct"]) ?? 1]
        overrides = r["overrides"] as? [String: JSON] ?? [:]
        ignore = Set(budgets["ignore"] as? [String] ?? [])
    }

    /// The change beyond which `key` counts as regressed or improved (absolute, in the metric's unit).
    func threshold(_ key: String, base: Double) -> Double {
        let k = kind(of: key)
        let o = overrides[key] ?? [:]
        let isTail = key.hasSuffix("_p95_ms") || key.hasSuffix("_max_ms")
        let p = number(o["pct"]) ?? (isTail ? p95Pct : pct[k] ?? 10)
        let unit = key.hasSuffix("_per_s") ? "per_s" : key.hasSuffix("_pct") ? "pct" : key.hasSuffix("_ms") ? "ms"
            : key.hasSuffix("_s") ? "s" : "mb"
        let floor = number(o["min_delta"]) ?? minDelta[unit] ?? 0
        return max(abs(base) * p / 100, floor)
    }
}

func compare(_ args: [String]) {
    guard let resultsPath = args.first else { fail("usage: compare <results.json> --baseline B --budgets G") }
    var baselinePath: String?, budgetsPath: String?, markdownPath: String?, failingPath: String?
    var i = 1
    while i < args.count {
        guard i + 1 < args.count else { fail("\(args[i]) needs a value") }
        switch args[i] {
        case "--baseline": baselinePath = args[i + 1]
        case "--budgets": budgetsPath = args[i + 1]
        case "--markdown": markdownPath = args[i + 1]
        case "--failing": failingPath = args[i + 1]
        default: fail("unknown option \(args[i])")
        }
        i += 2
    }
    let results = readJSON(resultsPath)
    let baseline: JSON = baselinePath.flatMap { FileManager.default.fileExists(atPath: $0) ? readJSON($0) : nil } ?? [:]
    let budgets: JSON = budgetsPath.map(readJSON) ?? [:]
    let rules = Rules(budgets)
    let caps = budgets["caps"] as? [String: [String: JSON]] ?? [:]
    let resultSets = results["results"] as? [String: JSON] ?? [:]
    let baseSets = baseline["results"] as? [String: JSON] ?? [:]
    let resultMachine = results["machine"] as? JSON
    let baseMachine = baseline["machine"] as? JSON
    let sameMachine = baseMachine == nil || (resultMachine?["model"] as? String) == (baseMachine?["model"] as? String)
        && (resultMachine?["chip"] as? String) == (baseMachine?["chip"] as? String)

    var md: [String] = []
    let config = results["config"] as? JSON ?? [:]
    md.append("# Chroma performance report")
    md.append("")
    md.append("- **Commit**: `\(config["git_sha"] ?? "?")` on `\(config["git_branch"] ?? "?")` · \(results["date"] ?? "")")
    md.append("- **Machine**: \(machineLabel(resultMachine))")
    if let notes = config["notes"] as? JSON, !notes.isEmpty {
        md.append("- **Conditions**: " + notes.keys.sorted().map { "\($0) \(notes[$0] ?? "")" }.joined(separator: " · "))
    }
    if let b = baseline["config"] as? JSON {
        md.append("- **Baseline**: `\(b["git_sha"] ?? "?")` · \(baseline["date"] ?? "") · \(machineLabel(baseMachine))")
    } else {
        md.append("- **Baseline**: none (only budgets are checked)")
    }
    if !sameMachine {
        md.append("")
        md.append("> **Different machine from the baseline**: relative regressions are reported but don't fail the gate. Record a baseline on this machine with `--update-baseline`.")
    }

    var failingConfigs: [String] = []
    var summary: [(String, [Status: Int])] = []
    var sections: [String] = []
    var headline: [String: [String: Row]] = [:]
    let order = ["simple", "medium", "complex"]
    let configs = Set(resultSets.keys).union(baseSets.keys.filter { resultSets[$0] != nil })
        .sorted { a, b in
            let (sa, fa) = (a.split(separator: "/").first.map(String.init) ?? a, a.split(separator: "/").last.map(String.init) ?? a)
            let (sb, fb) = (b.split(separator: "/").first.map(String.init) ?? b, b.split(separator: "/").last.map(String.init) ?? b)
            let ia = order.firstIndex(of: sa) ?? 99, ib = order.firstIndex(of: sb) ?? 99
            let formats = ["rgba8", "rgba16u", "rgba16f"]
            return ia != ib ? ia < ib : (formats.firstIndex(of: fa) ?? 9, fa) < (formats.firstIndex(of: fb) ?? 9, fb)
        }
    for name in configs {
        let set = resultSets[name] ?? [:]
        let metrics = set["metrics"] as? JSON ?? [:]
        let info = set["info"] as? JSON ?? [:]
        let base = (baseSets[name]?["metrics"] as? JSON) ?? [:]
        let capSet = benchmarkCaps(name, in: caps)
        var rows: [Row] = []
        let printed = (set["order"] as? [String]) ?? (baseSets[name]?["order"] as? [String]) ?? []
        let rank = Dictionary(printed.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let keys = Set(metrics.keys).union(base.keys).union(capSet.keys).sorted { a, b in
            (rank[a] ?? Int.max, a) < (rank[b] ?? Int.max, b)
        }
        for key in keys where !rules.ignore.contains(key) {
            let v = number(metrics[key]), b = number(base[key])
            let capSpec = capSet[key]
            let capIsMin = capSpec?["min"] != nil
            let cap = number(capSpec?["max"]) ?? number(capSpec?["min"])
            let known = capSpec?["known_failing"] as? String
            var row = Row(key: key, value: v, text: nil, base: b, cap: cap, capIsMin: capIsMin, known: known, status: .ok)
            guard let v else {
                row.status = (b != nil || cap != nil) ? .missing : .info
                rows.append(row); continue
            }
            let lowerIsBetter = kind(of: key) != .rate
            if let b {
                let worse = lowerIsBetter ? v - b : b - v
                let t = rules.threshold(key, base: b)
                if worse > t { row.status = .regressed } else if -worse > t { row.status = .improved }
                if row.status == .regressed && !sameMachine { row.status = .ok; row.note = "slower than baseline (other machine)" }
            } else {
                row.status = .new
            }
            if let cap {
                let over = capIsMin ? v < cap : v > cap
                if over {
                    if row.status != .regressed { row.status = known != nil ? .known : .overBudget }
                    else if known == nil { row.note = "also over budget" }
                } else if known != nil, row.status != .regressed {
                    row.status = .fixed
                }
            }
            if row.status == .known, let known { row.note = known }
            rows.append(row)
        }
        // Informational strings (canvas size etc.) head the table.
        var counts: [Status: Int] = [:]
        for r in rows { counts[r.status, default: 0] += 1 }
        summary.append((name, counts))
        if rows.contains(where: { $0.status.fails }) { failingConfigs.append(name) }
        for r in rows { headline[r.key, default: [:]][name] = r }

        var s: [String] = []
        let canvas = info["canvas"].map { "\($0)" } ?? name
        let runCount = set["run_count"].map { "\($0)" } ?? "?"
        let layers = info["layers"].map { ", \($0) layers" } ?? ""
        s.append("## \(name) — \(canvas)\(layers), \(runCount) run(s)")
        s.append("")
        s.append("| Metric | Value | Baseline | Δ | Budget | Status |")
        s.append("| --- | ---: | ---: | ---: | ---: | --- |")
        for r in rows {
            let value = r.value.map { format($0, r.key) } ?? "—"
            let baseText = r.base.map { format($0, r.key) } ?? "—"
            var delta = "—"
            if let v = r.value, let b = r.base {
                delta = abs(b) > 1e-9 ? String(format: "%+.0f%%", (v - b) / abs(b) * 100) : String(format: "%+.2f", v - b)
            }
            let budget = r.cap.map { (r.capIsMin ? "≥ " : "≤ ") + format($0, r.key) } ?? ""
            let note = r.note.isEmpty ? "" : " (\(r.note))"
            s.append("| `\(r.key)` | \(value) | \(baseText) | \(delta) | \(budget) | \(r.status.icon)\(r.status.rawValue)\(note) |")
        }
        sections.append(s.joined(separator: "\n"))
    }

    md.append("")
    md.append("## Summary")
    md.append("")
    md.append("| Config | ok | improved | new | known failing | fixed | **regressed** | **over budget** | **missing** |")
    md.append("| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
    for (name, c) in summary {
        let cols: [Status] = [.ok, .improved, .new, .known, .fixed, .regressed, .overBudget, .missing]
        md.append("| \(name) | " + cols.map { "\(c[$0] ?? 0)" }.joined(separator: " | ") + " |")
    }
    md.append("")
    md.append(failingConfigs.isEmpty
        ? "**Gate: PASS** — no regressions beyond the thresholds and no untracked budget breaches."
        : "**Gate: FAIL** — \(failingConfigs.joined(separator: ", ")) (see ✖ rows).")
    md.append("")
    let keyMetrics = budgets["headline"] as? [String] ?? []
    if !keyMetrics.isEmpty {
        md.append("## Headline metrics")
        md.append("")
        md.append("| Metric | " + configs.joined(separator: " | ") + " |")
        md.append("| --- |" + String(repeating: " ---: |", count: configs.count))
        for key in keyMetrics {
            let cells = configs.map { c -> String in
                guard let r = headline[key]?[c], let v = r.value else { return "—" }
                let cap = r.cap.map { " / " + format($0, key) } ?? ""
                return "\(r.status.icon)\(format(v, key))\(cap)"
            }
            md.append("| `\(key)` | " + cells.joined(separator: " | ") + " |")
        }
        md.append("")
        md.append("Cells: value / budget where one is set.")
        md.append("")
    }
    md.append("Legend: ✖ fails the gate · ◦ known failing (over a budget, tracked) · ★ a known-failing budget now passes: clear `known_failing` · ▼ better than baseline beyond the threshold: consider `--update-baseline` · • new metric.")
    md.append("")
    md.append(contentsOf: sections.flatMap { [$0, ""] })

    let text = md.joined(separator: "\n")
    print(text)
    if let markdownPath {
        do { try text.write(toFile: markdownPath, atomically: true, encoding: .utf8) } catch { fail("cannot write \(markdownPath)") }
    }
    if let failingPath {
        let list = failingConfigs.joined(separator: "\n") + (failingConfigs.isEmpty ? "" : "\n")
        do { try list.write(toFile: failingPath, atomically: true, encoding: .utf8) } catch { fail("cannot write \(failingPath)") }
    }
    exit(failingConfigs.isEmpty ? 0 : 1)
}

// MARK: - baseline

func updateBaseline(_ args: [String]) {
    guard args.count == 2 else { fail("usage: baseline <results.json> <baseline.json>") }
    let results = readJSON(args[0])
    var baseline: JSON = FileManager.default.fileExists(atPath: args[1]) ? readJSON(args[1]) : [:]
    var sets = baseline["results"] as? [String: JSON] ?? [:]
    if let old = baseline["machine"] as? JSON, let new = results["machine"] as? JSON,
       (old["model"] as? String) != (new["model"] as? String) || (old["chip"] as? String) != (new["chip"] as? String) {
        sets = [:] // A baseline only makes sense for one machine: start over.
    }
    for (name, set) in results["results"] as? [String: JSON] ?? [:] {
        var s = set
        s["runs"] = nil
        sets[name] = s
    }
    baseline = ["schema": 1, "date": results["date"] ?? "", "machine": results["machine"] ?? [:],
                "config": results["config"] ?? [:], "results": sets]
    writeJSON(baseline, args[1])
    print("Baseline updated: \(args[1]) (\((results["results"] as? JSON)?.keys.sorted().joined(separator: ", ") ?? ""))")
}

// MARK: - main

var argv = Array(CommandLine.arguments.dropFirst())
guard let command = argv.first else { fail("usage: bench-report collect|compare|baseline …") }
argv.removeFirst()
switch command {
case "collect": collect(argv)
case "compare": compare(argv)
case "baseline": updateBaseline(argv)
#if CHROMA_BENCH_AB
case "paired": paired(argv)
#endif
default: fail("unknown command \(command)")
}
