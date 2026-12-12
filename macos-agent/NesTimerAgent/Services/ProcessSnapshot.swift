import AppKit
import Darwin

/// Reads the live process table (libproc) joined with NSWorkspace app info, for `DeepLock`.
enum ProcessSnapshot {
    static func current() -> [ProcSnapshot] {
        let apps = Dictionary(
            NSWorkspace.shared.runningApplications.map { ($0.processIdentifier, $0) },
            uniquingKeysWith: { a, _ in a }
        )

        let capacity = Int(proc_listallpids(nil, 0)) + 64
        guard capacity > 64 else { return [] }
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = Int(proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size)))
        guard count > 0 else { return [] }

        var result: [ProcSnapshot] = []
        result.reserveCapacity(count)
        var pathBuf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))

        for pid in pids.prefix(count) where pid > 0 {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            // Fails for processes we may not inspect (other users): those are never targets anyway.
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { continue }

            let pathLen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
            let name = pathLen > 0
                ? (String(cString: pathBuf) as NSString).lastPathComponent
                : withUnsafeBytes(of: info.pbi_comm) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }

            let app = apps[pid]
            result.append(ProcSnapshot(
                pid: pid,
                ppid: Int32(info.pbi_ppid),
                uid: info.pbi_uid,
                startTime: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec,
                executableName: name,
                bundleID: app?.bundleIdentifier,
                isRegularApp: app?.activationPolicy == .regular
            ))
        }
        return result
    }
}
