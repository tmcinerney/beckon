import AppKit
import Darwin
import Foundation

/// A non-seizing HID open keeps the system keyboard usable. This additional
/// lease excludes cooperating previews and stays held until manager teardown.
/// Never unlink the live lock file. A second inode would permit two owners.
final class ControllerLease {
    private let descriptor: Int32

    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/sh.trav.beckon.pad-preview.lock")
    }

    init?(url: URL) {
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_uid == geteuid(),
              flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return nil
        }
        descriptor = fd
    }

    deinit { close(descriptor) }
}

/// A leftover socket can conservatively block control. Never probe the daemon or remove its files.
enum ControllerPresence {
    static func socketPaths(environment: [String: String], home: String) -> Set<String> {
        var paths = Set(["\(home)/.local/state/beckon/beckon.sock"])
        if let root = environment["XDG_RUNTIME_DIR"], root.hasPrefix("/") {
            paths.insert("\(root)/beckon.sock")
        }
        if let state = environment["XDG_STATE_HOME"], state.hasPrefix("/") {
            paths.insert("\(state)/beckon/beckon.sock")
        }
        return paths
    }

    static var detected: Bool {
        let fm = FileManager.default
        return detected(
            knownApp: {
                ["it.focusense.input-app", "com.openai.codex"].contains(where: {
                    !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty
                })
            },
            knownSocket: {
                socketPaths(environment: ProcessInfo.processInfo.environment,
                            home: fm.homeDirectoryForCurrentUser.path).contains { fm.fileExists(atPath: $0) }
            },
            localExecutable: localDaemonPresent
        )
    }

    static func detected(knownApp: () -> Bool, knownSocket: () -> Bool, localExecutable: () -> Bool?) -> Bool {
        if knownApp() || knownSocket() { return true }
        // Missing process visibility is not evidence that ownership is free.
        return localExecutable() ?? true
    }

    private static func localDaemonPresent() -> Bool? {
        // KERN_PROC_UID filters by effective UID. The bulk query avoids
        // per-process syscalls on the HID queue and never reads arguments or environment.
        var selector = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: geteuid())]
        let selectorCount = UInt32(selector.count)
        let stride = MemoryLayout<kinfo_proc>.stride
        for _ in 0..<2 {
            var size = 0
            guard sysctl(&selector, selectorCount, nil, &size, nil, 0) == 0, size > 0 else { return nil }
            var processes = [kinfo_proc](repeating: kinfo_proc(), count: (size + stride - 1) / stride)
            size = processes.count * stride
            let capacity = size
            let error = processes.withUnsafeMutableBytes { buffer in
                sysctl(&selector, selectorCount, buffer.baseAddress, &size, nil, 0) == 0 ? 0 : errno
            }
            if error == ENOMEM { continue } // A process may have started after sizing the buffer.
            guard error == 0, size > 0, size <= capacity, size.isMultiple(of: stride) else { return nil }
            return daemonPresent(in: processes.prefix(size / stride), currentPID: getpid())
        }
        return nil
    }

    static func daemonPresent(in processes: some Collection<kinfo_proc>, currentPID: pid_t) -> Bool? {
        var sawSelf = false
        for entry in processes {
            let process = entry.kp_proc
            if process.p_pid == currentPID {
                sawSelf = true
                continue
            }
            guard process.p_stat != SZOMB else { continue }
            let isDaemon = withUnsafeBytes(of: process.p_comm) { bytes in
                bytes.prefix { $0 != 0 }.elementsEqual("beckon".utf8)
            }
            if isDaemon { return true }
        }
        // If the kernel hid the caller too, this snapshot cannot establish absence.
        return sawSelf ? false : nil
    }
}
