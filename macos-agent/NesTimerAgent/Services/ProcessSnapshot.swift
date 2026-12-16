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
            let startTime = info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
            var keepRunning = false
            if let bid = app?.bundleIdentifier, let org = DeepLockRules.keepRunningBundleIDs[bid] {
                keepRunning = KeepRunningVerifier.isSigned(pid: pid, startTime: startTime, organization: org)
            }
            result.append(ProcSnapshot(
                pid: pid,
                ppid: Int32(info.pbi_ppid),
                uid: info.pbi_uid,
                startTime: startTime,
                executableName: name,
                bundleID: app?.bundleIdentifier,
                isRegularApp: app?.activationPolicy == .regular,
                keepRunning: keepRunning
            ))
        }
        return result
    }
}

/// Checks that a running process is signed with an Apple-issued Developer ID certificate
/// belonging to `organization`, so a re-bundled app claiming Roblox's bundle ID is still
/// frozen. Dynamic check of the running code (cheap); cached per pid + start time.
enum KeepRunningVerifier {
    private static var cache: [Int32: (start: UInt64, ok: Bool)] = [:]

    static func isSigned(pid: Int32, startTime: UInt64, organization: String) -> Bool {
        if let hit = cache[pid], hit.start == startTime { return hit.ok }
        let ok = check(pid: pid, organization: organization)
        cache[pid] = (startTime, ok)
        NSLog("[NesTimerAgent] KeepRunning: pid \(pid) signed by \"\(organization)\" → \(ok ? "kept running" : "NOT verified, will be frozen")")
        return ok
    }

    private static func check(pid: Int32, organization: String) -> Bool {
        var code: SecCode?
        let attrs = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess, let code else { return false }
        // Apple anchor + Developer ID intermediate + leaf issued to the vendor's organization.
        let text = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists " +
            "and certificate leaf[field.1.2.840.113635.100.6.1.13] exists " +
            "and certificate leaf[subject.O] = \"\(organization)\""
        var req: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &req) == errSecSuccess, let req else { return false }
        return SecCodeCheckValidity(code, [], req) == errSecSuccess
    }
}
