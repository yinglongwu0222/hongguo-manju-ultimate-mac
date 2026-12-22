import Darwin

/// Only sampled while the diagnostics tab is visible. Darwin reports both CPU
/// time and mach_absolute_time in host ticks. No helper processes or ADB calls.
struct PlaybackResources: Equatable {
    let emulatorPID: pid_t
    let timestamp: UInt64
    let cpuTicks: UInt64
    let footprint: UInt64

    static func sample(emulatorPID: pid_t) -> Self? {
        guard emulatorPID > 1, emulatorPID != getpid(),
              let app = usage(getpid()), let guest = usage(emulatorPID) else { return nil }
        return Self(emulatorPID: emulatorPID, timestamp: mach_absolute_time(),
                    cpuTicks: app.ri_user_time + app.ri_system_time + guest.ri_user_time + guest.ri_system_time,
                    footprint: app.ri_phys_footprint + guest.ri_phys_footprint)
    }

    /// As in Activity Monitor, one saturated core is 100%.
    func cpuPercent(since previous: Self) -> Double? {
        guard previous.emulatorPID == emulatorPID, timestamp > previous.timestamp,
              cpuTicks >= previous.cpuTicks else { return nil }
        return Double(cpuTicks - previous.cpuTicks) * 100 / Double(timestamp - previous.timestamp)
    }

    private static func usage(_ pid: pid_t) -> rusage_info_v0? {
        var info = rusage_info_v0()
        let status = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V0, $0)
            }
        }
        return status == 0 ? info : nil
    }
}
