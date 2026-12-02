#if os(Linux)
extension CPUSampler {
    static func readTicks() -> [CoreTicks]? {
        LinuxProc.readString("/proc/stat").flatMap { LinuxProc.coreTicks(stat: $0) }
    }

    static func readPressure() -> PressureLevel {
        LinuxPressure.cpuLevel(psi: LinuxProc.readString("/proc/pressure/cpu").flatMap(LinuxProc.psi))
    }
}
#endif
