import AppKit
import IOKit

// MARK: - CPU

struct CoreLoad { var user = 0.0, system = 0.0; var total: Double { user + system } }

final class CPU {
    private var last: [[UInt32]] = []

    /// Load of every core since the previous call, 0...1.
    func sample() -> [CoreLoad] {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var size: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &size) == KERN_SUCCESS,
              let info else { return [] }
        defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(size) * 4) }
        let now = (0..<Int(count)).map { core in
            (0..<Int(CPU_STATE_MAX)).map { UInt32(bitPattern: info[core * Int(CPU_STATE_MAX) + $0]) }
        }
        defer { last = now }
        guard last.count == now.count else { return now.map { _ in CoreLoad() } }
        return zip(now, last).map { new, old in
            let d = zip(new, old).map { Double($0 &- $1) }
            let all = d.reduce(0, +)
            guard all > 0 else { return CoreLoad() }
            return CoreLoad(user: (d[Int(CPU_STATE_USER)] + d[Int(CPU_STATE_NICE)]) / all, system: d[Int(CPU_STATE_SYSTEM)] / all)
        }
    }

    /// Core groups in the order macOS numbers the cores: slower ones first.
    static let groups: [(name: String, count: Int)] = {
        let levels = Int(number("hw.nperflevels"))
        return (0..<levels).reversed().map { (text("hw.perflevel\($0).name"), Int(number("hw.perflevel\($0).logicalcpu"))) }
    }()
}

func number(_ name: String) -> Int64 {
    var value: Int64 = 0
    var size = MemoryLayout<Int64>.size
    return sysctlbyname(name, &value, &size, nil, 0) == 0 ? value : 0
}

func text(_ name: String) -> String {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
    var bytes = [CChar](repeating: 0, count: size)
    return sysctlbyname(name, &bytes, &size, nil, 0) == 0 ? String(cString: bytes) : ""
}

// MARK: - Memory

struct Memory {
    var apps = 0.0, wired = 0.0, compressed = 0.0, swap = 0.0, total = 1.0      // bytes
    var pressure = 1            // 1 normal, 2 warning, 4 critical
    var used: Double { apps + wired + compressed }

    static func sample() -> Memory {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { return Memory() }
        let page = Double(getpagesize())
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        sysctlbyname("vm.swapusage", &swap, &size, nil, 0)
        return Memory(apps: max(0, Double(stats.internal_page_count) - Double(stats.purgeable_count)) * page,
                      wired: Double(stats.wire_count) * page, compressed: Double(stats.compressor_page_count) * page,
                      swap: Double(swap.xsu_used), total: Double(ProcessInfo.processInfo.physicalMemory),
                      pressure: Int(number("kern.memorystatus_vm_pressure_level")))
    }
}

// MARK: - Fans (System Management Controller, read only)

final class Fans {
    private var connection: io_connect_t = 0

    init() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return }
        IOServiceOpen(service, mach_task_self_, 0, &connection)
        IOObjectRelease(service)
    }

    /// Byte offsets of the kernel's 80-byte request structure.
    private func call(_ request: [UInt8]) -> [UInt8]? {
        var output = [UInt8](repeating: 0, count: 80)
        var size = 80
        guard connection != 0, IOConnectCallStructMethod(connection, 2, request, 80, &output, &size) == KERN_SUCCESS,
              output[40] == 0 else { return nil }
        return output
    }

    private func read(_ key: String) -> Double? {
        var request = [UInt8](repeating: 0, count: 80)
        request.replaceSubrange(0..<4, with: key.utf8.reversed())
        request[42] = 9                                             // describe the key
        guard let info = call(request) else { return nil }
        request.replaceSubrange(28..<32, with: info[28..<32])
        request[42] = 5                                             // read it
        guard let answer = call(request) else { return nil }
        switch String(decoding: info[32..<36].reversed(), as: UTF8.self) {
        case "flt ":
            let bits = (0..<4).reduce(UInt32(0)) { $0 | UInt32(answer[48 + $1]) << (8 * UInt32($1)) }
            return Double(Float(bitPattern: bits))
        case "ui8 ": return Double(answer[48])
        default: return nil
        }
    }

    func sample() -> [(rpm: Double, max: Double)] {
        (0..<Int(read("FNum") ?? 0)).compactMap { i in read("F\(i)Ac").map { ($0, read("F\(i)Mx") ?? 0) } }
    }
}

// MARK: - Temperature (Apple silicon die sensors; private but unprivileged IOKit calls)

@_silgen_name("IOHIDEventSystemClientCreate") private func hidCreate(_ allocator: CFAllocator?) -> Unmanaged<AnyObject>?
@_silgen_name("IOHIDEventSystemClientSetMatching") private func hidMatch(_ client: AnyObject, _ matching: CFDictionary) -> Int32
@_silgen_name("IOHIDEventSystemClientCopyServices") private func hidServices(_ client: AnyObject) -> Unmanaged<CFArray>?
@_silgen_name("IOHIDServiceClientCopyProperty") private func hidProperty(_ service: AnyObject, _ key: CFString) -> Unmanaged<AnyObject>?
@_silgen_name("IOHIDServiceClientCopyEvent") private func hidEvent(_ service: AnyObject, _ type: Int64, _ options: Int32, _ time: Int64) -> Unmanaged<AnyObject>?
@_silgen_name("IOHIDEventGetFloatValue") private func hidFloat(_ event: AnyObject, _ field: Int32) -> Double

final class Thermometer {
    private var client: AnyObject?
    private var dies: [AnyObject] = []

    init() {
        guard let client = hidCreate(kCFAllocatorDefault)?.takeRetainedValue() else { return }
        self.client = client
        _ = hidMatch(client, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
        let all = hidServices(client)?.takeRetainedValue() as? [AnyObject] ?? []
        dies = all.filter { (hidProperty($0, "Product" as CFString)?.takeRetainedValue() as? String)?.contains("tdie") == true }
    }

    func sample() -> Double? {
        let values = dies.compactMap { hidEvent($0, 15, 0, 0)?.takeRetainedValue() }
            .map { hidFloat($0, 15 << 16) }.filter { $0 > 5 && $0 < 130 }
        return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }
}

// MARK: - What is using it, grouped by app

struct AppLoad: Identifiable {
    var id: String              // bundle path, or the program name
    var name: String
    var cpu = 0.0               // percent of one core, like Activity Monitor
    var memory = 0.0            // bytes
}

/// Measures every process the way Activity Monitor does: CPU time used since the previous
/// sample divided by the time that passed, and the physical footprint as memory.
/// Your own processes are read straight from the kernel (nanosecond CPU time, exact footprint);
/// only processes owned by the system need `ps`, which is allowed to see them.
final class Processes: @unchecked Sendable {   // used by one task at a time
    private struct Seen { var cpu: UInt64; var start: UInt64; var id: String }
    private var seen: [pid_t: Seen] = [:]
    private var sampled: UInt64 = 0
    private let numer: UInt64, denom: UInt64

    init() {
        var timebase = mach_timebase_info()
        mach_timebase_info(&timebase)
        numer = UInt64(timebase.numer); denom = UInt64(max(1, timebase.denom))
    }

    func sample() -> [AppLoad] {
        // A baseline older than a few seconds would average over minutes: take a fresh one first.
        if sampled == 0 || DispatchTime.now().uptimeNanoseconds - sampled > 6_000_000_000 {
            _ = read()
            usleep(500_000)
        }
        return read()
    }

    private func read() -> [AppLoad] {
        let now = DispatchTime.now().uptimeNanoseconds
        let wall = sampled == 0 ? 0 : Double(now - sampled)
        sampled = now

        var pids = [pid_t](repeating: 0, count: 8192)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        var next: [pid_t: Seen] = [:], hidden: [pid_t] = [0], apps: [String: AppLoad] = [:]

        func add(_ pid: pid_t, cpu: UInt64, start: UInt64, memory: Double, id: () -> String) {
            let old = seen[pid].flatMap { $0.start == start ? $0 : nil }
            let entry = Seen(cpu: cpu, start: start, id: old?.id ?? id())
            next[pid] = entry
            var app = apps[entry.id] ?? AppLoad(id: entry.id, name: Self.name(of: entry.id))
            if let old, wall > 0, cpu >= old.cpu { app.cpu += Double(cpu - old.cpu) / wall * 100 }
            app.memory += memory
            apps[entry.id] = app
        }

        for pid in pids.prefix(max(0, count)) where pid > 0 {
            var info = rusage_info_v4()
            let status = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            guard status == 0 else { hidden.append(pid); continue }
            add(pid, cpu: (info.ri_user_time + info.ri_system_time) * numer / denom, start: info.ri_proc_start_abstime,
                memory: Double(info.ri_phys_footprint)) { Self.owner(path(of: pid)) }
        }

        // System processes: ps can see them. Its CPU time has 10 ms steps and memory is resident size,
        // the closest figure macOS gives without administrator rights.
        for line in ps(hidden).split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard parts.count == 4, let pid = pid_t(parts[0]), let time = Self.seconds(parts[1]),
                  let rss = Double(parts[2]) else { continue }
            let path = parts[3].trimmingCharacters(in: .whitespaces)
            // A pid reused within two seconds shows up under another program; the path tells them apart.
            add(pid, cpu: UInt64(time * 1e9), start: UInt64(truncatingIfNeeded: path.hashValue), memory: rss * 1024) { Self.owner(path) }
        }
        seen = next
        return Array(apps.values)
    }

    private func ps(_ pids: [pid_t]) -> String {
        let process = Process(), out = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-wwo", "pid=,time=,rss=,comm=", "-p", pids.map(String.init).joined(separator: ",")]
        process.environment = ["LC_ALL": "C"]
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// "[dd-]hh:mm:ss[.ss]" or "mm:ss.ss" into seconds.
    static func seconds(_ text: Substring) -> Double? {
        let day = text.split(separator: "-")
        let days = day.count == 2 ? Double(day[0]) ?? 0 : 0
        var total = 0.0
        for part in (day.last ?? "").split(separator: ":") {
            guard let value = Double(part) else { return nil }
            total = total * 60 + value
        }
        return days * 86_400 + total
    }

    /// Helpers live inside their app, so the outermost bundle is who to blame.
    static func owner(_ path: String) -> String {
        path.range(of: ".app/").map { String(path[..<$0.lowerBound]) + ".app" } ?? path
    }

    static func name(of id: String) -> String {
        (id as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: "")
    }
}

private func path(of pid: pid_t) -> String {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    if proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 { return String(cString: buffer) }
    var name = [CChar](repeating: 0, count: 64)
    proc_name(pid, &name, UInt32(name.count))
    return String(cString: name)
}
