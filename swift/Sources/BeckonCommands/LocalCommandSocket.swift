import Darwin
import Foundation

package enum LocalCommandTransportError: LocalizedError, Equatable {
    case unavailable
    case alreadyListening
    case unsafeEndpoint
    case invalidPath
    case untrustedPeer
    case timedOut
    case invalidFrame
    case payloadTooLarge(Int)
    case systemCall(String, Int32)

    package var errorDescription: String? {
        switch self {
        case .unavailable:
            "Open Beckon and turn on Device → Allow command-line access."
        case .alreadyListening:
            "Beckon's command socket is already in use."
        case .unsafeEndpoint:
            "Beckon's command socket directory or socket has unexpected ownership, type, or permissions."
        case .invalidPath:
            "Beckon's command socket path is invalid or too long."
        case .untrustedPeer:
            "The command connection does not belong to the current user."
        case .timedOut:
            "The Beckon command connection timed out."
        case .invalidFrame:
            "The Beckon command connection ended with an invalid message."
        case .payloadTooLarge(let maximum):
            "The Beckon command message exceeds \(maximum) bytes."
        case .systemCall(let operation, let code):
            "\(operation) failed: \(String(cString: strerror(code)))."
        }
    }
}

struct LocalCommandEndpoint {
    private static let socketName = "command.sock"
    private static let ownerAttribute = "com.beckon.command-socket"
    private let path: String
    let directory: Int32
    let address: sockaddr_un

    init(directory override: URL?, create: Bool) throws {
        let url = try override ?? Self.defaultDirectory()
        guard url.isFileURL else { throw LocalCommandTransportError.invalidPath }
        var path = url.path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        let components = path.split(separator: "/")
        guard path.hasPrefix("/"), !path.utf8.contains(0), let name = components.last,
              !components.contains("."), !components.contains("..") else {
            throw LocalCommandTransportError.invalidPath
        }
        // macOS exposes these two system directories through standard aliases.
        // Use their physical paths so the remaining components can reject links.
        if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") { path = "/private" + path }
        self.path = path
        address = try LocalCommandSocket.address(path: path + "/" + Self.socketName)

        let parentPath = (path as NSString).deletingLastPathComponent
        let parent = open(parentPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { throw Self.directoryError(create: create, errno) }
        defer { close(parent) }
        let nameString = String(name)
        if create, mkdirat(parent, nameString, 0o700) != 0, errno != EEXIST {
            throw LocalCommandTransportError.systemCall("Create the command socket directory", errno)
        }
        let fd = openat(parent, nameString, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Self.directoryError(create: create, errno) }

        do {
            var info = stat()
            guard fstat(fd, &info) == 0 else {
                throw LocalCommandTransportError.systemCall("Inspect the command socket directory", errno)
            }
            guard info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700, !Self.hasACL(fd) else {
                throw LocalCommandTransportError.unsafeEndpoint
            }
        } catch {
            close(fd)
            throw error
        }
        directory = fd
    }

    func acquireListenerLease() throws {
        guard flock(directory, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { throw LocalCommandTransportError.alreadyListening }
            throw LocalCommandTransportError.systemCall("Reserve the command socket directory", errno)
        }
    }

    func address(for name: String) throws -> sockaddr_un {
        try LocalCommandSocket.address(path: path + "/" + name)
    }

    func socketStatus(named name: String = Self.socketName) throws -> stat? {
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw LocalCommandTransportError.systemCall("Inspect the command socket", errno)
        }
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid(), info.st_nlink == 1 else {
            throw LocalCommandTransportError.unsafeEndpoint
        }
        return info
    }

    func makeSocketPrivate(named name: String = Self.socketName) throws {
        guard fchmodat(directory, name, 0o600, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw LocalCommandTransportError.systemCall("Set the command socket permissions", errno)
        }
    }

    func ownsSocket(_ status: stat) throws -> Bool {
        let identity = Self.identity(of: status)
        var recorded = Data(count: identity.count)
        let result = recorded.withUnsafeMutableBytes {
            fgetxattr(directory, Self.ownerAttribute, $0.baseAddress, $0.count, 0, 0)
        }
        if result < 0 {
            if errno == ENOATTR || errno == ERANGE { return false }
            throw LocalCommandTransportError.systemCall("Identify the previous Beckon command socket", errno)
        }
        return result == identity.count && recorded == identity
    }

    func publishSocket(named name: String, matching status: stat) throws {
        // Publish ownership first. After a crash, the lease and recorded inode
        // distinguish our stale endpoint from an unrelated live socket.
        let identity = Self.identity(of: status)
        let recorded = identity.withUnsafeBytes {
            fsetxattr(directory, Self.ownerAttribute, $0.baseAddress, $0.count, 0, 0)
        }
        guard recorded == 0 else {
            throw LocalCommandTransportError.systemCall("Record ownership of the command socket", errno)
        }
        guard renameatx_np(directory, name, directory, Self.socketName, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw LocalCommandTransportError.alreadyListening }
            throw LocalCommandTransportError.systemCall("Publish the command socket", errno)
        }
    }

    @discardableResult
    func removeSocket(named name: String = Self.socketName, matching expected: stat) throws -> Bool {
        guard let current = try socketStatus(named: name),
              current.st_dev == expected.st_dev, current.st_ino == expected.st_ino else { return false }
        guard unlinkat(directory, name, 0) == 0 else {
            throw LocalCommandTransportError.systemCall("Remove the command socket", errno)
        }
        return true
    }

    private static func identity(of status: stat) -> Data {
        Data("\(status.st_dev):\(status.st_ino):\(status.st_birthtimespec.tv_sec):\(status.st_birthtimespec.tv_nsec)".utf8)
    }

    private static func defaultDirectory() throws -> URL {
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        guard length > 0 else {
            throw LocalCommandTransportError.systemCall("Find the per-user temporary directory", errno)
        }
        var path = [CChar](repeating: 0, count: length)
        let written = confstr(_CS_DARWIN_USER_TEMP_DIR, &path, length)
        guard written > 0, written <= length else { throw LocalCommandTransportError.invalidPath }
        return try path.withUnsafeBufferPointer {
            guard let start = $0.baseAddress else { throw LocalCommandTransportError.invalidPath }
            return URL(fileURLWithFileSystemRepresentation: start, isDirectory: true, relativeTo: nil)
                .appendingPathComponent("beckon-commands", isDirectory: true)
        }
    }

    private static func directoryError(create: Bool, _ code: Int32) -> LocalCommandTransportError {
        switch code {
        case ENOENT where !create: .unavailable
        case ELOOP, ENOTDIR: .unsafeEndpoint
        default: .systemCall("Open the command socket directory", code)
        }
    }

    private static func hasACL(_ fd: Int32) -> Bool {
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else {
            return errno != ENOENT && errno != ENOTSUP
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        return acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry) == 0
    }
}

enum LocalCommandSocket {
    static func address(path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        let pathBytes = path.utf8CString
        guard pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw LocalCommandTransportError.invalidPath
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { output in
            output.copyBytes(from: pathBytes.map { UInt8(bitPattern: $0) })
        }
        return address
    }

    static func open() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LocalCommandTransportError.systemCall("Open a local command socket", errno) }
        do {
            try configure(fd)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    static func configure(_ fd: Int32) throws {
        var noSignal: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw LocalCommandTransportError.systemCall("Configure a local command socket", errno)
        }
    }

    static func verifyPeer(_ fd: Int32) throws {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else {
            throw LocalCommandTransportError.systemCall("Read the command peer's credentials", errno)
        }
        guard uid == geteuid() else { throw LocalCommandTransportError.untrustedPeer }
    }

    static func bind(_ fd: Int32, to address: sockaddr_un) throws {
        let result = withAddress(address) { Darwin.bind(fd, $0, $1) }
        guard result == 0 else {
            if errno == EADDRINUSE { throw LocalCommandTransportError.alreadyListening }
            throw LocalCommandTransportError.systemCall("Bind the command socket", errno)
        }
    }

    static func connect(_ fd: Int32, to address: sockaddr_un) -> Int32 {
        withAddress(address) { Darwin.connect(fd, $0, $1) }
    }

    static func wait(_ fd: Int32, for events: Int16, until deadline: DispatchTime) throws {
        var descriptor = pollfd(fd: fd, events: events, revents: 0)
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard deadline.uptimeNanoseconds > now else { throw LocalCommandTransportError.timedOut }
            let remaining = deadline.uptimeNanoseconds - now
            let milliseconds = Int32(clamping: (remaining + 999_999) / 1_000_000)
            let result = poll(&descriptor, 1, milliseconds)
            if result > 0 { return }
            if result == 0 { throw LocalCommandTransportError.timedOut }
            if errno != EINTR { throw LocalCommandTransportError.systemCall("Poll the command socket", errno) }
        }
    }

    private static func withAddress<T>(_ address: sockaddr_un, call: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        var address = address
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                call($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }
}
