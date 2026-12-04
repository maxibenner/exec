import Darwin
import Foundation

/// Boundary samples only. No timer/signpost in the process being observed.
struct ProcessCost {
    enum Failure: Error, CustomStringConvertible {
        case read(pid_t, Int32), discontinuity
        var description: String {
            switch self {
            case let .read(pid, code): "Cannot read PID \(pid): \(String(cString: strerror(code)))"
            case .discontinuity: "Process identity or cumulative counters changed during measurement."
            }
        }
    }

    private let pid: pid_t
    private let ticks: UInt64
    private let usage: rusage_info_v6
    private static let secondsPerTick: Double = {
        var scale = mach_timebase_info_data_t()
        precondition(mach_timebase_info(&scale) == KERN_SUCCESS)
        return 1e-9 * Double(scale.numer) / Double(scale.denom)
    }()

    init(_ pid: pid_t = getpid()) throws {
        self.pid = pid
        var sample = rusage_info_v6()
        let rc = withUnsafeMutablePointer(to: &sample) { pointer in
            let buffer = UnsafeMutableRawPointer(pointer).assumingMemoryBound(to: rusage_info_t?.self)
            let rc = proc_pid_rusage(pid, RUSAGE_INFO_V6, buffer)
            // V2 is a prefix of V6. Keep CPU/I/O diagnostics on older kernels;
            // its zero-initialized, unwritten energy field will be reported as NA.
            if rc != 0 && (errno == EINVAL || errno == ENOTSUP) {
                return proc_pid_rusage(pid, RUSAGE_INFO_V2, buffer)
            }
            return rc
        }
        guard rc == 0 else { throw Failure.read(pid, errno) }
        ticks = mach_absolute_time()
        usage = sample
    }

    struct Interval {
        let wall, cpu: Double // seconds; CPU time is also in Mach ticks before conversion
        let energy: Double? // OS-attributed task joules, not wall/battery energy
        let instructions: UInt64?
        let interrupts, packageWakes, diskWriteBytes: UInt64
        let footprintMiB: Double // end of interval, not a phase peak

        var fields: String {
            let energyFields = energy.map { String(format: "task_mJ=%.3f task_mW=%.3f", $0 * 1000, $0 * 1000 / wall) }
                ?? "task_mJ=NA task_mW=NA"
            return String(format: "wall_s=%.4f cpu_s=%.5f cpu_pct=%.3f ", wall, cpu, 100 * cpu / wall)
                + energyFields + " instructions=\(instructions.map(String.init) ?? "NA")"
                + String(format: " irq_wakes=%llu pkg_idle_wakes=%llu disk_write_B=%llu footprint_MiB=%.2f",
                         interrupts, packageWakes, diskWriteBytes, footprintMiB)
        }
    }

    func since(_ old: Self) throws -> Interval {
        let a = old.usage, b = usage
        guard pid == old.pid, a.ri_proc_start_abstime == b.ri_proc_start_abstime, ticks > old.ticks,
              a.ri_user_time <= b.ri_user_time, a.ri_system_time <= b.ri_system_time,
              a.ri_energy_nj <= b.ri_energy_nj, a.ri_instructions <= b.ri_instructions, a.ri_interrupt_wkups <= b.ri_interrupt_wkups,
              a.ri_pkg_idle_wkups <= b.ri_pkg_idle_wkups, a.ri_diskio_byteswritten <= b.ri_diskio_byteswritten
        else { throw Failure.discontinuity }
        return Interval(wall: Double(ticks - old.ticks) * Self.secondsPerTick,
                        cpu: (Double(b.ri_user_time - a.ri_user_time) + Double(b.ri_system_time - a.ri_system_time)) * Self.secondsPerTick,
                        energy: b.ri_energy_nj == 0 ? nil : Double(b.ri_energy_nj - a.ri_energy_nj) * 1e-9,
                        instructions: b.ri_instructions == 0 ? nil : b.ri_instructions - a.ri_instructions,
                        interrupts: b.ri_interrupt_wkups - a.ri_interrupt_wkups,
                        packageWakes: b.ri_pkg_idle_wkups - a.ri_pkg_idle_wkups,
                        diskWriteBytes: b.ri_diskio_byteswritten - a.ri_diskio_byteswritten,
                        footprintMiB: Double(b.ri_phys_footprint) / 1_048_576)
    }
}

#if PROCESS_COST_COMMAND
@main private enum ProcessCostCommand {
    static func main() {
        let args = CommandLine.arguments.dropFirst()
        let pids = args.dropFirst(2).compactMap { Int32($0) }
        guard args.count >= 3, let seconds = Int(args[args.startIndex]),
              let samples = Int(args[args.startIndex + 1]), (1...900).contains(seconds), (1...(900 / seconds)).contains(samples),
              pids.count == args.count - 2, Set(pids).count == pids.count, pids.allSatisfy({ $0 > 0 }) else {
            FileHandle.standardError.write(Data("Usage: process-cost SECONDS_PER_SAMPLE SAMPLE_COUNT PID [PID ...] (max 900 seconds)\n".utf8))
            exit(2)
        }
        do {
            var previous = try pids.map(ProcessCost.init)
            for i in 1...samples {
                Thread.sleep(forTimeInterval: Double(seconds))
                // Take all boundaries before formatting/printing any of them.
                let next = try pids.map(ProcessCost.init)
                for j in pids.indices { print("sample=\(i) pid=\(pids[j])", try next[j].since(previous[j]).fields) }
                previous = next
            }
        } catch { FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1) }
    }
}
#endif
