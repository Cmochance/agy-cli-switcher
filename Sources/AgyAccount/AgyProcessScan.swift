import Darwin
import Foundation

// 一个进程的公开信息。都来自 <libproc.h> 和 sysctl(KERN_PROCARGS2)，只读，只看本用户的进程。
struct ScannedProcess: Equatable {
    var identity: TrackedProcess
    var parent: Int32
    var group: Int32
    // 控制终端，没有时是 nil。
    var terminalDevice: UInt32?
    // 控制终端的前台进程组。
    var terminalGroup: Int32
    var path: String?
    var arguments: [String]
    // 内核记的短名字（p_comm），读不到路径时用它。
    var command: String = ""

    var pid: Int32 { identity.pid }

    // 可执行文件名。登录 shell 的 argv[0] 带前导 -，这里按路径取，不受它影响。
    var executableName: String {
        if let path, !path.isEmpty {
            return URL(fileURLWithPath: path).lastPathComponent
        }
        if !command.isEmpty {
            return command
        }
        let first = arguments.first ?? ""
        let trimmed = first.hasPrefix("-") ? String(first.dropFirst()) : first
        return URL(fileURLWithPath: trimmed).lastPathComponent
    }
}

// 一个还开着的 agy，以及判断它能不能在原面板重启要用的东西。
struct AgySessionSnapshot: Equatable {
    var agy: ScannedProcess
    var tty: String?
    // 它持有的 presence/<cid>.lock，绝对路径。
    var presenceLocks: [String]
    var workingDirectory: String?
    // 从父进程开始，一直到 launchd 之前。
    var ancestors: [ScannedProcess]
}

enum ProcessInspector {
    // ownedOnly 为 false 时也读别的用户的进程：Ghostty 拉起的 /usr/bin/login 是 setuid root，
    // proc_pidinfo 读不了它（实测），这时和 ps 一样改用 sysctl(KERN_PROC_PID)，参数读不到就是空的。
    static func process(_ pid: Int32, ownedOnly: Bool = true) -> ScannedProcess? {
        guard pid > 0 else {
            return nil
        }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
            return ownedOnly ? nil : kernelProcess(pid)
        }
        guard !ownedOnly || info.pbi_uid == getuid(), info.pbi_status != UInt32(SZOMB) else {
            return nil
        }
        // NODEV 是 (dev_t)-1。
        let device = info.e_tdev == UInt32.max ? nil : info.e_tdev
        return ScannedProcess(
            identity: TrackedProcess(
                pid: pid,
                startSec: UInt64(info.pbi_start_tvsec),
                startUsec: UInt64(info.pbi_start_tvusec)
            ),
            parent: Int32(bitPattern: info.pbi_ppid),
            group: Int32(bitPattern: info.pbi_pgid),
            terminalDevice: device,
            terminalGroup: Int32(bitPattern: info.e_tpgid),
            path: executablePath(pid),
            arguments: arguments(pid) ?? [],
            command: withUnsafePointer(to: info.pbi_comm) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) { String(cString: $0) }
            }
        )
    }

    private static func kernelProcess(_ pid: Int32) -> ScannedProcess? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.stride,
              info.kp_proc.p_pid == pid, info.kp_proc.p_stat != CChar(SZOMB)
        else {
            return nil
        }
        let device = UInt32(bitPattern: info.kp_eproc.e_tdev)
        let started = info.kp_proc.p_un.__p_starttime
        return ScannedProcess(
            identity: TrackedProcess(pid: pid, startSec: UInt64(started.tv_sec), startUsec: UInt64(started.tv_usec)),
            parent: info.kp_eproc.e_ppid,
            group: info.kp_eproc.e_pgid,
            terminalDevice: device == UInt32.max ? nil : device,
            terminalGroup: info.kp_eproc.e_tpgid,
            path: executablePath(pid),
            arguments: arguments(pid) ?? [],
            command: withUnsafePointer(to: info.kp_proc.p_comm) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) { String(cString: $0) }
            }
        )
    }

    static func executablePath(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return length > 0 ? String(cString: buffer) : nil
    }

    // KERN_PROCARGS2：先是 argc，再是可执行文件路径和若干 NUL，之后是 argv 各项，再之后是环境变量。
    static func arguments(_ pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        var limit: Int32 = 0
        var limitSize = MemoryLayout<Int32>.size
        guard sysctl(&mib, 2, &limit, &limitSize, nil, 0) == 0, limit > 0 else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: Int(limit))
        var size = buffer.count
        mib = [CTL_KERN, KERN_PROCARGS2, pid]
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else {
            return nil
        }
        return parseProcessArguments(Array(buffer.prefix(size)))
    }

    static func parseProcessArguments(_ bytes: [UInt8]) -> [String]? {
        guard bytes.count > MemoryLayout<Int32>.size else {
            return nil
        }
        let count = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        var index = MemoryLayout<Int32>.size
        while index < bytes.count, bytes[index] != 0 {
            index += 1
        }
        while index < bytes.count, bytes[index] == 0 {
            index += 1
        }
        var result: [String] = []
        while result.count < Int(count), index < bytes.count {
            let start = index
            while index < bytes.count, bytes[index] != 0 {
                index += 1
            }
            result.append(String(decoding: bytes[start ..< index], as: UTF8.self))
            index += 1
        }
        return result.count == Int(count) ? result : nil
    }

    static func openFilePaths(_ pid: Int32) -> [String] {
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else {
            return []
        }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 32)
        let got = descriptors.withUnsafeMutableBufferPointer { buffer in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer.baseAddress, Int32(buffer.count * stride))
        }
        guard got > 0 else {
            return []
        }
        var paths: [String] = []
        let infoSize = Int32(MemoryLayout<vnode_fdinfowithpath>.stride)
        for descriptor in descriptors.prefix(Int(got) / stride) where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, infoSize) == infoSize else {
                continue
            }
            let path = withUnsafePointer(to: info.pvip.vip_path) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            if !path.isEmpty {
                paths.append(path)
            }
        }
        return paths
    }

    static func workingDirectory(_ pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else {
            return nil
        }
        let path = withUnsafePointer(to: info.pvi_cdir.vip_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        return path.isEmpty ? nil : path
    }

    static func ttyPath(device: UInt32) -> String? {
        guard let name = devname(dev_t(bitPattern: device), S_IFCHR) else {
            return nil
        }
        let text = String(cString: name)
        guard !text.isEmpty, text != "??" else {
            return nil
        }
        return "/dev/" + text
    }

    static func ancestors(of process: ScannedProcess) -> [ScannedProcess] {
        var chain: [ScannedProcess] = []
        var next = process.parent
        var seen: Set<Int32> = [process.pid]
        while next > 1, chain.count < 64, seen.insert(next).inserted, let parent = Self.process(next, ownedOnly: false) {
            chain.append(parent)
            next = parent.parent
        }
        return chain
    }

    static func ancestorPIDs(of pid: Int32) -> Set<Int32> {
        guard let me = process(pid, ownedOnly: false) else {
            return []
        }
        return Set(ancestors(of: me).map(\.pid))
    }

    static func allPIDs() -> [Int32] {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else {
            return []
        }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 64)
        let count = pids.withUnsafeMutableBufferPointer { buffer in
            proc_listallpids(buffer.baseAddress, Int32(buffer.count * MemoryLayout<pid_t>.stride))
        }
        guard count > 0 else {
            return []
        }
        return Array(Set(pids.prefix(min(pids.count, Int(count))).filter { $0 > 0 })).sorted()
    }
}

// Ghostty 的进程按 .app 里 Info.plist 的 bundle id 认，不按进程名猜。
enum GhosttyApp {
    static let bundleIdentifier = "com.mitchellh.ghostty"

    static func isGhostty(path: String?) -> Bool {
        guard let path, let range = path.range(of: ".app/Contents/MacOS/") else {
            return false
        }
        let bundle = String(path[..<range.lowerBound]) + ".app"
        return Bundle(path: bundle)?.bundleIdentifier == bundleIdentifier
    }

    static func runningPID() -> Int32? {
        ProcessInspector.allPIDs().first { pid in
            guard let path = ProcessInspector.executablePath(pid), path.hasSuffix(".app/Contents/MacOS/ghostty") else {
                return false
            }
            return ProcessInspector.process(pid) != nil && isGhostty(path: path)
        }
    }
}

struct SystemSessionScanner {
    func snapshots() -> [AgySessionSnapshot] {
        SystemProcessList().runningAgyProcesses().compactMap { tracked in
            guard let agy = ProcessInspector.process(tracked.pid), agy.identity == tracked else {
                return nil
            }
            let locks = ProcessInspector.openFilePaths(agy.pid).filter(isPresenceLock)
            return AgySessionSnapshot(
                agy: agy,
                tty: agy.terminalDevice.flatMap(ProcessInspector.ttyPath(device:)),
                presenceLocks: Array(Set(locks)).sorted(),
                workingDirectory: ProcessInspector.workingDirectory(agy.pid),
                ancestors: ProcessInspector.ancestors(of: agy)
            )
        }
    }

    private func isPresenceLock(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        return url.pathExtension == "lock" && url.deletingLastPathComponent().lastPathComponent == "presence"
    }
}
