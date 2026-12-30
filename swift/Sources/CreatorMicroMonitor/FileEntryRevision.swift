import Darwin

struct EntryIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let birthSeconds: Int
    let birthNanoseconds: Int

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
    }
}

struct EntryRevision: Equatable, Sendable {
    let identity: EntryIdentity
    let changedSeconds: Int
    let changedNanoseconds: Int
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let mode: mode_t
    let owner: uid_t
    let group: gid_t
    let links: nlink_t
    let flags: UInt32
    let size: off_t

    init(_ info: stat) {
        identity = EntryIdentity(info)
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanoseconds = info.st_ctimespec.tv_nsec
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
        mode = info.st_mode
        owner = info.st_uid
        group = info.st_gid
        links = info.st_nlink
        flags = info.st_flags
        size = info.st_size
    }
}
