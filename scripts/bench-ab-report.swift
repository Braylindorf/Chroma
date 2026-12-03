// Paired comparison for bench-ab.sh. Compiled with bench-report.swift for its BENCH parser and units.
import Foundation

private let minimumPercent = 5.0
private let controlMultiplier = 2.0
private let printResolution = 0.01

private func loadText(_ path: String) -> String {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { fail("cannot read \(path)") }
    return text
}

private func directories(_ path: String) -> [String] {
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { fail("cannot list \(path)") }
    return names.sorted()
}

private enum Arm: String, CaseIterable {
    case base = "a", candidate = "b", controlA = "aa-a", controlB = "aa-b"
}

private struct Sample {
    var metrics: [String: Double] = [:]
    var processes: [JSON] = []

    init(directory: String, phases: [String]) {
        for phase in phases {
            let log = "\(directory)/\(phase).log"
            let entries = benchEntries(in: loadText(log))
            guard !entries.isEmpty else { fail("no BENCH metrics in \(log)") }
            let load = loadText(log + ".load").trimmingCharacters(in: .newlines).components(separatedBy: "\t")
            guard load.count == 3, let seconds = Int(load[2]) else { fail("invalid load record for \(log)") }
            processes.append(["scenario": phase, "load_start_1m": Double(load[0]).map { $0 as Any } ?? NSNull(),
                              "load_end_1m": Double(load[1]).map { $0 as Any } ?? NSNull(), "elapsed_seconds": seconds])
            for (key, value) in entries where kind(of: key) != .info {
                guard let number = Double(value), number.isFinite else { fail("invalid \(key) in \(log)") }
                guard metrics.updateValue(number, forKey: key) == nil else { fail("duplicate \(key) in \(log)") }
            }
        }
    }

    var json: JSON { ["metrics": metrics, "processes": processes] }
}

private struct MetricComparison {
    let base: [Double]
    let candidate: [Double]
    let controlA: [Double]
    let controlB: [Double]

    var positive: Bool { (base + candidate + controlA + controlB).allSatisfy { $0 > 0 } }

    // Compare either direction against the same percentage envelope. For zero and signed
    // metrics (such as footprint deltas), use the metric's own unit.
    func change(_ a: Double, _ b: Double) -> Double {
        guard positive else { return b - a }
        let magnitude = (max(a, b) / min(a, b) - 1) * 100
        return b < a ? -magnitude : magnitude
    }

    func evaluate(_ key: String, capSpec: JSON?) -> (JSON, String) {
        var json: JSON = [:]
        let lowerIsBetter = kind(of: key) != .rate
        let capIsMinimum = capSpec?["min"] != nil
        let cap = number(capSpec?[capIsMinimum ? "min" : "max"])
        let budgetText = cap.map { (capIsMinimum ? "≥ " : "≤ ") + format($0, key) } ?? "—"
        var budgetBreach = false
        var medians: [String] = [], best: [String] = []
        for (name, values) in [("base", base), ("candidate", candidate)] {
            guard !values.isEmpty else {
                medians.append("—")
                best.append("—")
                continue
            }
            let middle = median(values)
            let fastest = lowerIsBetter ? values.min() ?? middle : values.max() ?? middle
            json["\(name)_median"] = middle
            json["\(name)_best"] = fastest
            medians.append(format(middle, key))
            best.append(format(fastest, key))
            if let cap, name == "candidate" { budgetBreach = capIsMinimum ? middle < cap : middle > cap }
        }
        if let cap {
            json["budget"] = [capIsMinimum ? "min" : "max": cap]
            json["budget_breach"] = budgetBreach
        }
        var ratio = "—", counts = "—", control = "—", resolution = "—"
        var verdict = "unpaired"
        if !base.isEmpty {
            let changes = zip(controlA, controlB).map(change)
            let spread = changes.map(abs).max() ?? 0
            let baseMedian = abs(median(base))
            let floor = positive ? max(minimumPercent, 100 * printResolution / baseMedian)
                                 : max(printResolution, baseMedian * minimumPercent / 100)
            let threshold = max(floor, controlMultiplier * spread)
            let display = positive ? { (d: Double) in String(format: "%.1f%%", d) } : { format($0, key) }
            json["control_changes"] = changes
            json["control_spread"] = spread
            json["resolution"] = threshold
            json["change_scale"] = positive ? "percent" : "metric_unit"
            control = display(spread)
            resolution = "cannot resolve below \(display(threshold))"
            if !candidate.isEmpty {
                let ratios = zip(base, candidate).map { $0 == 0 ? nil : $1 / $0 }
                if ratios.allSatisfy({ $0 != nil }) {
                    let middle = median(ratios.compactMap { $0 })
                    json["median_pair_ratio"] = middle
                    ratio = String(format: "%.3f×", middle)
                }
                let deltas = zip(base, candidate).map(change)
                let worse = deltas.map { lowerIsBetter ? $0 : -$0 }
                let slower = worse.filter { $0 > 0 }.count
                let faster = worse.filter { $0 < 0 }.count
                let tied = worse.count - slower - faster
                json["pair_changes"] = deltas
                json["pairs_worse"] = slower
                json["pairs_better"] = faster
                json["pairs_tied"] = tied
                counts = "\(slower) / \(faster) / \(tied)"
                if worse.allSatisfy({ $0 > threshold }) { verdict = "real regression" }
                else if worse.allSatisfy({ $0 < -threshold }) { verdict = "real improvement" }
                else { verdict = "inside noise" }
            }
        }
        json["verdict"] = verdict
        let budgetCell = budgetBreach ? "**\(budgetText) breached**" : budgetText
        let row = "| `\(key)` | \(medians.joined(separator: " / ")) | \(ratio) | \(best.joined(separator: " / ")) | \(counts) | \(control) | \(verdict) | \(resolution) | \(budgetCell) |"
        return (json, row)
    }
}

func paired(_ args: [String]) {
    guard args.count == 11, let pairCount = Int(args[7]), pairCount >= 3,
          let repeats = Int(args[8]), let seconds = Int(args[10]) else {
        fail("invalid paired report arguments")
    }
    let (root, budgets, out) = (args[0], readJSON(args[1]), args[2])
    let (base, candidate, branch, dirty) = (args[3], args[4], args[5], args[6] == "true")
    let phases = args[9] == "all" ? ["resource", "chroma", "psd"] : ["resource"]
    let caps = budgets["caps"] as? [String: [String: JSON]] ?? [:]
    let ignore = Set(budgets["ignore"] as? [String] ?? [])
    let host = machine()
    let date = ISO8601DateFormatter().string(from: Date())
    var sections: [String] = []
    var loadValues: [Double] = []
    var results: JSON = [:]
    var totals = ["real regression": 0, "real improvement": 0, "inside noise": 0,
                  "unpaired": 0, "budget breaches": 0]
    for size in directories(root) {
        for format in directories("\(root)/\(size)") {
            let config = "\(size)/\(format)"
            var runs: [Arm: [Sample]] = [:]
            var pairs: [JSON] = []
            for pair in 1...pairCount {
                let path = "\(root)/\(config)/\(pair)"
                var record: JSON = ["pair": pair, "candidate_first": pair.isMultiple(of: 2)]
                for arm in Arm.allCases {
                    let sample = Sample(directory: "\(path)/\(arm.rawValue)", phases: phases)
                    runs[arm, default: []].append(sample)
                    record[arm.rawValue] = sample.json
                    for process in sample.processes {
                        loadValues.append(contentsOf: ["load_start_1m", "load_end_1m"].compactMap { number(process[$0]) })
                    }
                }
                pairs.append(record)
            }

            let capSet = benchmarkCaps(config, in: caps).filter { phases.count > 1 || !$0.key.hasPrefix("fresh_open_") }
            let keys = Set(runs.values.flatMap { $0.flatMap { $0.metrics.keys } }).union(capSet.keys).subtracting(ignore)
            var rows: [String] = []
            var metrics: JSON = [:]
            for key in keys.sorted() {
                func values(_ arm: Arm) -> [Double] {
                    let values = runs[arm, default: []].compactMap { $0.metrics[key] }
                    guard values.isEmpty || values.count == pairCount else {
                        fail("\(config) \(key) is missing from some \(arm.rawValue) runs")
                    }
                    return values
                }
                let a = values(.base), b = values(.candidate)
                let aaA = values(.controlA), aaB = values(.controlB)
                guard a.count == aaA.count, a.count == aaB.count else {
                    fail("\(config) \(key) is missing from one side of the A/A control")
                }
                if capSet[key] != nil, b.isEmpty { fail("\(config) did not report budgeted metric \(key)") }
                let comparison = MetricComparison(base: a, candidate: b, controlA: aaA, controlB: aaB)
                let (metric, row) = comparison.evaluate(key, capSpec: capSet[key])
                totals[metric["verdict"] as? String ?? "unpaired", default: 0] += 1
                if metric["budget_breach"] as? Bool == true { totals["budget breaches", default: 0] += 1 }
                metrics[key] = metric
                rows.append(row)
            }
            results[config] = ["metrics": metrics, "pairs": pairs]
            sections += ["## \(config)", "",
                         "| Metric | Medians (A / B) | Median B ÷ A | Best (A / B) | Pairs worse / better / tied | A/A max spread | Verdict | Resolution | Candidate budget |",
                         "| --- | ---: | ---: | ---: | ---: | ---: | --- | --- | --- |"]
            sections += rows + [""]
        }
    }
    guard !results.isEmpty else { fail("no paired benchmark results") }
    let breaches = totals["budget breaches", default: 0]
    let regressions = totals["real regression", default: 0]
    let improvements = totals["real improvement", default: 0]
    let inside = totals["inside noise", default: 0]
    let unpaired = totals["unpaired", default: 0]
    let passed = regressions == 0 && breaches == 0
    let summary = "\(regressions) real regressions, \(improvements) real improvements, \(inside) inside noise, \(unpaired) unpaired, \(breaches) budget breaches"
    let loadRange = loadValues.min().flatMap { min in loadValues.max().map { max in
        String(format: "%.2f–%.2f", min, max)
    }} ?? "unavailable"
    let report = [
        "# Chroma paired benchmark", "",
        "- Base `\(base)` and candidate `\(candidate)` on `\(branch)`\(dirty ? " with working-tree changes" : "")",
        "- \(machineLabel(host)) · \(date)",
        "- \(pairCount) A/B pairs and \(pairCount) A/A pairs per configuration · \(repeats) in-process repeats · \(seconds) s elapsed",
        "- One-minute load \(loadRange) across test starts and ends. JSON records every process.", "",
        "**Gate \(passed ? "PASS" : "FAIL")** · \(summary)", "",
        "A real change requires every A/B pair to move the same way by more than \(minimumPercent)%, \(controlMultiplier)× the maximum absolute A/A change, and \(printResolution) metric units relative to the base median. Percentage changes use larger ÷ smaller − 1. When a sample is zero or negative, the comparison uses absolute differences and scales the percentage floor to the magnitude of the base median. At higher rates, more is better. Candidate medians are checked against the absolute budgets.", "",
        "The resolution is an observed limit for these runs. Load can hide small effects, especially for millisecond timings. Unpaired metrics appeared on only one revision.", "",
    ] + sections
    do { try report.joined(separator: "\n").write(toFile: out + ".md", atomically: true, encoding: .utf8) }
    catch { fail("cannot write \(out).md: \(error)") }
    writeJSON(["schema": 1, "date": date, "machine": host, "base_sha": base, "candidate_sha": candidate,
               "candidate_branch": branch, "candidate_dirty": dirty, "pair_count": pairCount, "repeats": repeats,
               "elapsed_seconds": seconds, "scenarios": phases, "passed": passed, "summary": totals,
               "rule": ["minimum_percent": minimumPercent, "control_multiplier": controlMultiplier,
                        "minimum_absolute": printResolution, "direction": "every pair outside threshold"],
               "results": results], out + ".json")
    print("Gate \(passed ? "PASS" : "FAIL") · \(summary)")
    print("Elapsed \(seconds) s · one-minute load \(loadRange)")
    exit(passed ? 0 : 1)
}
