// Energy and CPU meter for one process you own (no sudo): samples proc_pid_rusage(RUSAGE_INFO_V6)
// at the start and end of a window and prints ENERGY key=value lines.
//
//   scripts/energy.sh <pid> <seconds> [label]
//
// power_mw comes from the kernel's per-task energy counters (ri_energy_nj, Apple silicon; CPU only,
// the GPU is not attributed). p_core_energy_pct is the share spent on performance cores;
// wakeups_per_s counts package-idle and interrupt wakeups (what keeps a Mac out of deep idle).
import Darwin
import Foundation

struct Sample {
    var info = rusage_info_v6()
    let wall = DispatchTime.now().uptimeNanoseconds

    init?(pid: pid_t) {
        let rc = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V6, $0)
            }
        }
        if rc != 0 { return nil }
    }
}

let args = CommandLine.arguments
guard args.count >= 3, let pid = pid_t(args[1]), let seconds = Double(args[2]) else {
    FileHandle.standardError.write("usage: energy <pid> <seconds> [label]\n".data(using: .utf8)!)
    exit(2)
}
let prefix = args.count > 3 ? args[3] + "_" : ""
var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)
func ns(_ ticks: UInt64) -> Double { Double(ticks) * Double(timebase.numer) / Double(timebase.denom) }

guard let a = Sample(pid: pid) else {
    FileHandle.standardError.write("energy: cannot read pid \(pid) (not running or not yours)\n".data(using: .utf8)!)
    exit(1)
}
Thread.sleep(forTimeInterval: seconds)
guard let b = Sample(pid: pid) else {
    FileHandle.standardError.write("energy: pid \(pid) exited during the window\n".data(using: .utf8)!)
    exit(1)
}
let wall = Double(b.wall - a.wall) / 1e9
let cpu = (ns(b.info.ri_user_time - a.info.ri_user_time) + ns(b.info.ri_system_time - a.info.ri_system_time)) / 1e9
let energy = Double(b.info.ri_energy_nj - a.info.ri_energy_nj)
let pEnergy = Double(b.info.ri_penergy_nj - a.info.ri_penergy_nj)
let wakeups = Double((b.info.ri_pkg_idle_wkups - a.info.ri_pkg_idle_wkups) + (b.info.ri_interrupt_wkups - a.info.ri_interrupt_wkups))
let instructions = Double(b.info.ri_instructions - a.info.ri_instructions)
let pInstructions = Double(b.info.ri_pinstructions - a.info.ri_pinstructions)
func line(_ key: String, _ value: Double, _ format: String = "%.2f") {
    print("ENERGY \(prefix)\(key)=\(String(format: format, value))")
}
line("window_s", wall)
line("cpu_pct", cpu / wall * 100)
line("power_mw", energy / wall / 1e6)
line("energy_mj", energy / 1e6)
line("p_core_energy_pct", energy > 0 ? pEnergy / energy * 100 : 0)
line("p_core_instructions_pct", instructions > 0 ? pInstructions / instructions * 100 : 0)
line("wakeups_per_s", wakeups / wall, "%.1f")
line("footprint_mb", Double(b.info.ri_phys_footprint) / 1_048_576, "%.0f")
