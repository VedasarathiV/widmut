import Darwin
import Foundation

/// A small process fingerprint used to guard actions against PID reuse.
/// The start time is supplied by the kernel and remains stable for a process' lifetime.
struct ProcessIdentity: Hashable, Sendable {
    let pid: Int32
    let startSeconds: UInt64
    let startMicroseconds: UInt64
    let processName: String
    let executablePath: String?

    var isAppleSystemExecutable: Bool {
        Self.isAppleSystemExecutable(at: executablePath)
    }

    static func isAppleSystemExecutable(at path: String?) -> Bool {
        guard let path else { return false }
        return path.hasPrefix("/System/") || path.hasPrefix("/usr/libexec/") || path.hasPrefix("/sbin/")
    }

    static func capture(pid: Int32, expectedName: String? = nil) -> ProcessIdentity? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        var nameBuffer = [CChar](repeating: 0, count: 64)
        let nameLength = nameBuffer.withUnsafeMutableBufferPointer {
            proc_name(pid, $0.baseAddress, UInt32($0.count))
        }
        guard nameLength > 0 else { return nil }
        let name = String(cString: nameBuffer)
        if let expectedName, name.caseInsensitiveCompare(expectedName) != .orderedSame { return nil }
        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let pathLength = pathBuffer.withUnsafeMutableBufferPointer {
            proc_pidpath(pid, $0.baseAddress, UInt32($0.count))
        }
        let executablePath = pathLength > 0 ? String(cString: pathBuffer) : nil
        return ProcessIdentity(
            pid: pid,
            startSeconds: info.pbi_start_tvsec,
            startMicroseconds: info.pbi_start_tvusec,
            processName: name,
            executablePath: executablePath
        )
    }

    var isCurrent: Bool {
        guard let current = Self.capture(pid: pid) else { return false }
        return current == self
    }
}

struct ListeningPortInventory: Sendable {
    let ports: [ListeningPort]
    let error: String?

    static func coalescingSockets(_ entries: [ListeningPort]) -> [ListeningPort] {
        let grouped = Dictionary(grouping: entries, by: { "\($0.pid):\($0.port)" })
        return grouped.values.compactMap { sockets in
            guard let first = sockets.first else { return nil }
            return ListeningPort(
                pid: first.pid,
                processName: first.processName,
                port: first.port,
                addresses: sockets.flatMap(\.addresses),
                commandPath: first.commandPath,
                processIdentity: sockets.compactMap(\.processIdentity).first
            )
        }.sorted { $0.port == $1.port ? $0.pid < $1.pid : $0.port < $1.port }
    }
}
