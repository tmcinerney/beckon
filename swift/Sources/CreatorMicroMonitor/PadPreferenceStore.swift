import Darwin
import Foundation

package struct PadPreferenceStore: Sendable {
    private static let documentLimit = 256 * 1024
    private static let oversizedDocument = Problem.invalid("The document exceeds 256 KiB.")

    package enum Problem: LocalizedError, Equatable {
        case changed, managed, unsupportedVersion(Int), invalid(String), filesystem(String)

        package var errorDescription: String? {
            switch self {
            case .changed:
                return "Pad preferences changed on disk. Reload them before making another edit."
            case .managed:
                return "Pad preferences are managed. Edit the source file and reload."
            case .unsupportedVersion(let version):
                return "Pad preferences use unsupported version \(version)."
            case .invalid(let reason):
                return "Pad preferences are invalid. \(reason)"
            case .filesystem(let reason):
                return "Could not access pad preferences. \(reason)"
            }
        }
    }

    package struct Snapshot: Equatable, Sendable {
        package let preferences: PadPreferences
        package let isReadOnly: Bool
        package var exists: Bool { document != nil }
        fileprivate let url: URL
        fileprivate let document: Data?
        fileprivate let directoryPath: [DirectoryComponent]
        fileprivate let entry: EntryRevision?
        fileprivate let target: EntryRevision?
    }

    package let url: URL

    package static var defaultURL: URL {
        let xdg = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]
        let root = xdg.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config", isDirectory: true)
        return root.appendingPathComponent("beckon/pad-layout.json")
    }

    package init(url: URL = Self.defaultURL) {
        self.url = url.standardizedFileURL
    }

    package func load() throws -> Snapshot {
        guard url.isFileURL else { throw Problem.filesystem("The settings location must be a file URL.") }
        return try access {
            let directory = try openDirectory()
            defer { if let fd = directory.fd { close(fd) } }
            return try read(in: directory)
        }
    }

    package func save(_ preferences: PadPreferences, replacing snapshot: Snapshot) throws -> Snapshot {
        try Task.checkCancellation()
        guard snapshot.url == url else { throw Problem.changed }
        guard !snapshot.isReadOnly else { throw Problem.managed }
        guard (preferences.layoutRevision?.utf8.count ?? 0) <= Self.documentLimit else {
            throw Self.oversizedDocument
        }
        try preferences.validate()

        return try access {
            // Check before creating anything, then check again under the directory lock.
            let existing = try load()
            try check(existing, matches: snapshot)
            if existing.exists, preferences == existing.preferences { return existing }

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            var data = try encoder.encode(PadPreferenceDocument(preferences))
            data.append(0x0a)
            guard data.count <= Self.documentLimit else { throw Self.oversizedDocument }

            let directory = try openDirectory(creatingFrom: snapshot.directoryPath)
            guard let fd = directory.fd else { throw Problem.changed }
            defer { close(fd) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK { throw Problem.changed }
                throw Self.ioError("Lock settings directory")
            }
            try Task.checkCancellation()
            guard !directory.managed else { throw Problem.managed }
            try check(read(in: directory), matches: snapshot, expectedPath: directory.path)

            let temporary = ".pad-layout-\(UUID().uuidString).tmp"
            let file = openat(fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard file >= 0 else { throw Self.ioError("Create temporary settings file") }
            defer {
                close(file)
                unlinkat(fd, temporary, 0)
            }
            guard fchmod(file, 0o600) == 0 else { throw Self.ioError("Set settings file permissions") }
            let temp = try Self.status(of: file)
            guard !Self.hasProtectedMetadata(file), temp.st_uid == geteuid(),
                  snapshot.target.map({ $0.group == temp.st_gid }) ?? true else { throw Problem.managed }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            let currentDirectory = try openDirectory()
            guard let currentFD = currentDirectory.fd else { throw Problem.changed }
            defer { close(currentFD) }
            guard currentDirectory.path == directory.path else { throw Problem.changed }
            try check(read(in: currentDirectory), matches: snapshot, expectedPath: directory.path)

            let name = url.lastPathComponent
            if snapshot.exists {
                // Darwin rename has no expected-inode argument. Check the entry
                // immediately before replacing it while holding our writer lock.
                guard try Self.entryStatus(name, in: currentFD).map(EntryRevision.init) == snapshot.entry else {
                    throw Problem.changed
                }
                try Task.checkCancellation()
                guard renameat(fd, temporary, fd, name) == 0 else { throw Self.ioError("Replace settings file") }
            } else {
                try Task.checkCancellation()
                guard renameatx_np(fd, temporary, fd, name, UInt32(RENAME_EXCL)) == 0 else {
                    if errno == EEXIST { throw Problem.changed }
                    throw Self.ioError("Publish settings file")
                }
            }
            let saved = try load()
            guard saved.directoryPath == directory.path,
                  saved.target?.identity == EntryIdentity(temp), saved.document == data else { throw Problem.changed }
            return saved
        }
    }

    private func check(_ current: Snapshot, matches original: Snapshot, expectedPath: [DirectoryComponent]? = nil) throws {
        guard !current.isReadOnly else { throw Problem.managed }
        guard current.directoryPath == (expectedPath ?? original.directoryPath),
              current.entry == original.entry, current.target == original.target,
              current.document == original.document else {
            throw Problem.changed
        }
    }

    private typealias Directory = (fd: Int32?, managed: Bool, path: [DirectoryComponent])

    // Walk the path at directory descriptors so a link in any component cannot redirect a write.
    private func openDirectory(creatingFrom expectedPath: [DirectoryComponent]? = nil) throws -> Directory {
        var fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw Self.ioError("Open root directory") }
        var linked = false
        do {
            var path = [DirectoryComponent(target: EntryIdentity(try Self.status(of: fd)), link: nil)]
            if let expectedPath, expectedPath.first != path.first { throw Problem.changed }
            for part in directoryComponents() {
                let entry = try Self.entryStatus(part, in: fd)
                let isLink = entry.map { $0.st_mode & S_IFMT == S_IFLNK } ?? false
                if let expectedPath {
                    if isLink { throw Problem.managed }
                    if expectedPath.indices.contains(path.count) {
                        guard entry.map(EntryIdentity.init) == expectedPath[path.count].target else {
                            throw Problem.changed
                        }
                    } else {
                        guard entry == nil else { throw Problem.changed }
                        guard try !Self.isManagedDirectory(fd) else { throw Problem.managed }
                        if mkdirat(fd, part, 0o700) != 0 {
                            if errno == EEXIST { throw Problem.changed }
                            throw Self.ioError("Create settings directory")
                        }
                    }
                } else if entry == nil {
                    let managed = linked ? true : try Self.isManagedDirectory(fd)
                    close(fd)
                    return (nil, managed, path)
                }
                linked = linked || isLink
                let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | (isLink ? 0 : O_NOFOLLOW)
                let next = openat(fd, part, flags)
                guard next >= 0 else {
                    if errno == ENOENT || errno == ELOOP { throw Problem.changed }
                    throw Self.ioError("Open settings directory")
                }
                close(fd)
                fd = next
                let identity = EntryIdentity(try Self.status(of: fd))
                if let entry, !isLink, EntryIdentity(entry) != identity {
                    throw Problem.changed
                }
                path.append(DirectoryComponent(target: identity, link: isLink ? entry.map(EntryRevision.init) : nil))
            }
            let managed = linked ? true : try Self.isManagedDirectory(fd)
            return (fd, managed, path)
        } catch {
            close(fd)
            throw error
        }
    }

    private func directoryComponents() -> ArraySlice<String> {
        let parts = url.deletingLastPathComponent().pathComponents
        // macOS hands out temporary directory paths under /var and /tmp. Resolve
        // only these root aliases. The remaining components must pass the link check.
        guard parts.count > 1, ["var", "tmp", "etc"].contains(parts[1]),
              let actual = realpath("/" + parts[1], nil) else { return parts.dropFirst() }
        defer { free(actual) }
        guard String(cString: actual) == "/private/" + parts[1] else { return parts.dropFirst() }
        return (["private"] + parts.dropFirst())[...]
    }

    private func read(in directory: Directory) throws -> Snapshot {
        let name = url.lastPathComponent
        guard let dir = directory.fd, let entry = try Self.entryStatus(name, in: dir) else {
            return Snapshot(preferences: PadPreferences(), isReadOnly: directory.managed, url: url,
                            document: nil, directoryPath: directory.path, entry: nil, target: nil)
        }
        let isLink = entry.st_mode & S_IFMT == S_IFLNK
        guard isLink || entry.st_mode & S_IFMT == S_IFREG else {
            throw Problem.invalid("The settings path does not refer to a regular file.")
        }
        let flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | (isLink ? 0 : O_NOFOLLOW)
        let fd = openat(dir, name, flags)
        guard fd >= 0 else {
            if isLink { throw Problem.managed }
            throw Self.ioError("Open settings file")
        }
        defer { close(fd) }
        let info = try Self.status(of: fd)
        guard info.st_mode & S_IFMT == S_IFREG else {
            throw Problem.invalid("The settings path does not refer to a regular file.")
        }
        guard info.st_size <= off_t(Self.documentLimit) else { throw Self.oversizedDocument }
        let opened = EntryRevision(info)
        let named = EntryRevision(entry)
        guard isLink || opened == named else { throw Problem.changed }
        let managed = directory.managed || isLink || !Self.mayReplaceFile(info, effectiveUser: geteuid())
            || Self.hasProtectedMetadata(fd) || !Self.hasWriteAccess(name, in: dir, to: opened.identity)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = try handle.read(upToCount: Self.documentLimit + 1) ?? Data()
        guard data.count <= Self.documentLimit else { throw Self.oversizedDocument }
        guard try EntryRevision(Self.status(of: fd)) == opened,
              try Self.entryStatus(name, in: dir).map(EntryRevision.init) == named else { throw Problem.changed }
        if isLink {
            var followed = stat()
            guard fstatat(dir, name, &followed, 0) == 0, EntryRevision(followed) == opened else {
                throw Problem.changed
            }
        }
        let preferences: PadPreferences
        do {
            preferences = try PadPreferenceDocument.decode(data)
        } catch let problem as Problem {
            throw problem
        } catch {
            throw Problem.invalid("Check the JSON and field types in pad-layout.json.")
        }
        return Snapshot(preferences: preferences, isReadOnly: managed, url: url, document: data,
                        directoryPath: directory.path, entry: named, target: opened)
    }

    static func mayReplaceFile(_ info: stat, effectiveUser: uid_t) -> Bool {
        info.st_uid == effectiveUser && info.st_nlink == 1 && info.st_flags == 0
            && info.st_mode & (S_IWUSR | S_IWGRP | S_IWOTH) != 0
            && info.st_mode & (S_ISUID | S_ISGID | S_ISVTX) == 0
    }

    private static func hasWriteAccess(_ name: String, in directory: Int32, to identity: EntryIdentity) -> Bool {
        // No truncation and no data write. The open tests actual effective access to this inode.
        let file = openat(directory, name, O_WRONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard file >= 0 else { return false }
        defer { close(file) }
        return (try? status(of: file)).map(EntryIdentity.init) == identity
    }

    private static func isManagedDirectory(_ fd: Int32) throws -> Bool {
        let info = try status(of: fd)
        let restrictiveFlags = UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND)
        return info.st_uid != geteuid() || info.st_flags & restrictiveFlags != 0
            || hasACL(fd) || faccessat(fd, ".", W_OK | X_OK, AT_EACCESS) != 0
    }

    private static func hasProtectedMetadata(_ fd: Int32) -> Bool {
        if hasACL(fd) { return true }
        let attributes = flistxattr(fd, nil, 0, 0)
        if attributes <= 0 { return attributes < 0 && errno != ENOTSUP }

        // macOS can attach its own provenance to newly created files, including
        // our staging file. Any other extended attribute makes the file managed.
        let provenance = Array("com.apple.provenance".utf8CString)
        guard attributes == provenance.count else { return true }
        var names = [CChar](repeating: 0, count: attributes)
        return flistxattr(fd, &names, attributes, 0) != attributes || names != provenance
    }

    private static func hasACL(_ fd: Int32) -> Bool {
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else {
            return errno != ENOENT && errno != ENOTSUP
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        return acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry) == 0
    }

    private static func status(of fd: Int32) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Self.ioError("Inspect settings descriptor") }
        return info
    }

    private static func entryStatus(_ name: String, in directory: Int32) throws -> stat? {
        var status = stat()
        if fstatat(directory, name, &status, AT_SYMLINK_NOFOLLOW) == 0 { return status }
        if errno == ENOENT { return nil }
        throw ioError("Inspect settings path")
    }

    private static func ioError(_ operation: String) -> Problem {
        let code = errno
        return .filesystem("\(operation) failed (\(String(cString: strerror(code)))).")
    }

    private func access<Result>(_ operation: () throws -> Result) throws -> Result {
        do {
            return try operation()
        } catch let problem as Problem {
            throw problem
        } catch {
            throw Problem.filesystem(error.localizedDescription)
        }
    }
}

fileprivate struct DirectoryComponent: Equatable, Sendable {
    let target: EntryIdentity
    let link: EntryRevision?
}
