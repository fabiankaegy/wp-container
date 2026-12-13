import Darwin
import Foundation

/// The host's open file table: `kern.num_files` against `kern.maxfiles`.
///
/// Each container VM holds one host file descriptor for every guest inode it
/// has cached from a virtiofs share, so a large site folder can use tens of
/// thousands of entries. When the table fills, macOS refuses to start new
/// processes ("Too many open files in system").
public struct SystemOpenFiles: Sendable, Equatable {
    public let open: Int
    public let max: Int

    /// The fraction of `max` in use at which a warning shows.
    public static let warningFraction = 0.8

    public init(open: Int, max: Int) {
        self.open = open
        self.max = max
    }

    public var fraction: Double { max > 0 ? Double(open) / Double(max) : 0 }

    public var isNearLimit: Bool { max > 0 && fraction >= Self.warningFraction }

    /// A one-line warning when the table is near its limit, else nil.
    public var warning: String? {
        guard isNearLimit else { return nil }
        return "macOS has \(open) of \(max) files open (\(Int((fraction * 100).rounded()))%). "
            + "New apps and commands fail when the limit is reached. Stop sites you are not using to release files."
    }

    /// Reads both counters with `sysctlbyname`. Nil when either read fails.
    public static func current() -> SystemOpenFiles? {
        guard let open = sysctlInt("kern.num_files"), let max = sysctlInt("kern.maxfiles") else { return nil }
        return SystemOpenFiles(open: open, max: max)
    }

    private static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0, size == MemoryLayout<Int32>.size else { return nil }
        return Int(value)
    }
}

/// Open file counts of the `com.apple.Virtualization.VirtualMachine` process
/// behind each running container.
///
/// The VM process is an XPC service with no arguments, so the container it
/// belongs to is read from the files it holds open: it keeps the container's
/// `kernel.bin`, `initfs.ext4`, `rootfs.ext4` and `vminitd.log` open, all
/// inside `…/containers/<container name>/`.
public enum VMOpenFiles {
    static let vmExecutableName = "com.apple.Virtualization.VirtualMachine"
    static let bundleFileNames: Set<String> = ["kernel.bin", "initfs.ext4", "rootfs.ext4", "vminitd.log"]
    /// The container bundle files are opened first, so the lowest fds are checked first.
    static let identifyingFDLimit = 16

    /// The container name for a file a VM process holds open, or nil when the
    /// path is not one of the files in a container bundle.
    public static func containerName(fromVMFilePath path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 3,
              bundleFileNames.contains(String(parts[parts.count - 1])),
              parts[parts.count - 3] == "containers" else { return nil }
        let name = String(parts[parts.count - 2])
        return name.isEmpty ? nil : name
    }

    /// The summed count over `containers`, or nil when none of them has a VM.
    public static func total(containers: [String], counts: [String: Int]) -> Int? {
        let live = containers.compactMap { counts[$0] }
        return live.isEmpty ? nil : live.reduce(0, +)
    }

    /// Open file count per container name for every VM process this user can
    /// inspect. Uses libproc only, so a call costs a few milliseconds.
    public static func countsByContainer() -> [String: Int] {
        var result: [String: Int] = [:]
        for pid in allPIDs() where isVMProcess(pid) {
            guard let fds = fileDescriptors(of: pid), let name = containerName(of: pid, fds: fds) else { continue }
            result[name, default: 0] += fds.count
        }
        return result
    }

    static func allPIDs() -> [pid_t] {
        let needed = proc_listallpids(nil, 0)
        guard needed > 0 else { return [] }
        // Room for processes that start between the two calls.
        var pids = [pid_t](repeating: 0, count: Int(needed) + 64)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return [] }
        return Array(pids.prefix(Int(count))).filter { $0 > 0 }
    }

    static func isVMProcess(_ pid: pid_t) -> Bool {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        let path = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        return path.hasSuffix("/" + vmExecutableName)
    }

    /// The fd list of `pid`. The size-only call returns the table's allocated
    /// size, so the real count comes from the second call that fills the buffer.
    static func fileDescriptors(of pid: pid_t) -> [proc_fdinfo]? {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let estimate = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard estimate > 0 else { return nil }
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(estimate) / stride + 32)
        let used = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard used > 0 else { return nil }
        return Array(fds.prefix(Int(used) / stride))
    }

    /// Checks the lowest fds first, then the rest, so a VM that opens its
    /// bundle files later is still found.
    static func containerName(of pid: pid_t, fds: [proc_fdinfo]) -> String? {
        firstContainerName(of: pid, in: fds.prefix(identifyingFDLimit))
            ?? firstContainerName(of: pid, in: fds.dropFirst(identifyingFDLimit))
    }

    private static func firstContainerName(of pid: pid_t, in fds: ArraySlice<proc_fdinfo>) -> String? {
        for fd in fds where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            if let path = vnodePath(pid: pid, fd: fd.proc_fd), let name = containerName(fromVMFilePath: path) {
                return name
            }
        }
        return nil
    }

    static func vnodePath(pid: pid_t, fd: Int32) -> String? {
        var info = vnode_fdinfowithpath()
        let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        guard proc_pidfdinfo(pid, fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { return nil }
        return withUnsafeBytes(of: info.pvip.vip_path) { raw in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
    }
}
