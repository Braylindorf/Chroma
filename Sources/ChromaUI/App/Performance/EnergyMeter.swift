// This process's own CPU energy, core mix and wakeups, read from the kernel's per-task counters
// (`proc_pid_rusage(RUSAGE_INFO_V6)`, Apple silicon; no sudo, no other process). The probe samples it at the
// start and end of each scenario; `scripts/energy.swift` is the same reading for a PID from outside.
import Darwin
import Foundation
import QuartzCore

/// One reading of the process's cumulative counters.
nonisolated struct EnergySample: Sendable {
    var info = rusage_info_v6()
    var wall = CACurrentMediaTime()

    /// nil if the kernel refuses (shouldn't happen for our own PID).
    static func now() -> EnergySample? {
        var s = EnergySample()
        let rc = withUnsafeMutablePointer(to: &s.info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0)
            }
        }
        s.wall = CACurrentMediaTime()
        return rc == 0 ? s : nil
    }
}

/// The difference between two samples, in the units the probe reports.
nonisolated struct EnergyReading: Sendable {
    var seconds: Double
    /// CPU time / wall time, all threads (100 = one core busy).
    var cpuPercent: Double
    /// Average CPU power (the GPU isn't attributed per task).
    var powerMilliwatts: Double
    var energyMillijoules: Double
    /// Share of the energy and of the retired instructions spent on performance cores.
    var pCoreEnergyPercent: Double
    var pCoreInstructionsPercent: Double
    /// Package-idle + interrupt wakeups per second (what keeps the Mac out of deep idle).
    var wakeupsPerSecond: Double
    var packageIdleWakeupsPerSecond: Double
    var interruptWakeupsPerSecond: Double

    init(from a: EnergySample, to b: EnergySample) {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        func ns(_ ticks: UInt64) -> Double { Double(ticks) * Double(timebase.numer) / Double(timebase.denom) }
        func d(_ x: UInt64, _ y: UInt64) -> Double { y >= x ? Double(y - x) : 0 }
        let wall = max(b.wall - a.wall, 1e-9)
        seconds = wall
        let cpu = (ns(b.info.ri_user_time &- a.info.ri_user_time) + ns(b.info.ri_system_time &- a.info.ri_system_time)) / 1e9
        cpuPercent = cpu / wall * 100
        let energy = d(a.info.ri_energy_nj, b.info.ri_energy_nj)
        let pEnergy = d(a.info.ri_penergy_nj, b.info.ri_penergy_nj)
        energyMillijoules = energy / 1e6
        powerMilliwatts = energy / wall / 1e6
        pCoreEnergyPercent = energy > 0 ? pEnergy / energy * 100 : 0
        let instructions = d(a.info.ri_instructions, b.info.ri_instructions)
        let pInstructions = d(a.info.ri_pinstructions, b.info.ri_pinstructions)
        pCoreInstructionsPercent = instructions > 0 ? pInstructions / instructions * 100 : 0
        let idle = d(a.info.ri_pkg_idle_wkups, b.info.ri_pkg_idle_wkups)
        let interrupt = d(a.info.ri_interrupt_wkups, b.info.ri_interrupt_wkups)
        packageIdleWakeupsPerSecond = idle / wall
        interruptWakeupsPerSecond = interrupt / wall
        wakeupsPerSecond = (idle + interrupt) / wall
    }

    /// `PROBE` key/value pairs under `energy_<scenario>_…`.
    func probeLines(_ scenario: String) -> [(String, String)] {
        let p = "energy_\(scenario)_"
        return [
            (p + "window_s", String(format: "%.2f", seconds)),
            (p + "cpu_pct", String(format: "%.2f", cpuPercent)),
            (p + "power_mw", String(format: "%.1f", powerMilliwatts)),
            (p + "energy_mj", String(format: "%.1f", energyMillijoules)),
            (p + "p_core_energy_pct", String(format: "%.1f", pCoreEnergyPercent)),
            (p + "p_core_instructions_pct", String(format: "%.1f", pCoreInstructionsPercent)),
            (p + "wakeups_per_s", String(format: "%.1f", wakeupsPerSecond)),
            (p + "pkg_idle_wakeups_per_s", String(format: "%.1f", packageIdleWakeupsPerSecond)),
            (p + "interrupt_wakeups_per_s", String(format: "%.1f", interruptWakeupsPerSecond)),
        ]
    }
}
