import Darwin
import Foundation

enum PrivateFileError: Error, Equatable {
    case unsafeDirectory, unsafeFile, invalidSize
}

struct PrivateDirectory: Sendable {
    let url: URL
    static let maximumFileSize = 512 * 1024

    private func posixError() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }

    private func withDirectory<Result>(_ body: (Int32) throws -> Result) throws -> Result {
        let path = url.path
        guard url.isFileURL, path.hasPrefix("/"), !path.utf8.contains(0),
            !path.split(separator: "/").contains(".."), !["", "/", "."].contains(url.lastPathComponent)
        else { throw PrivateFileError.unsafeDirectory }
        var parent = url.deletingLastPathComponent().path
        if parent == "/tmp" || parent.hasPrefix("/tmp/") || parent == "/var" || parent.hasPrefix("/var/") {
            parent = "/private" + parent
        }
        let parentFD = open(parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parentFD >= 0 else { throw posixError() }
        defer { _ = close(parentFD) }
        var parentInfo = stat()
        guard fstat(parentFD, &parentInfo) == 0, parentInfo.st_uid == geteuid() || parentInfo.st_uid == 0,
            parentInfo.st_mode & 0o022 == 0 || (parentInfo.st_uid == 0 && parentInfo.st_mode & S_ISVTX != 0)
        else { throw PrivateFileError.unsafeDirectory }
        let name = url.lastPathComponent
        if mkdirat(parentFD, name, 0o700) == 0 {
            guard fsync(parentFD) == 0 else { throw posixError() }
        } else if errno != EEXIST { throw posixError() }
        let directory = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw posixError() }
        defer { _ = close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700
        else { throw PrivateFileError.unsafeDirectory }
        return try body(directory)
    }

    /// Creates (if needed) and validates the 0700, owner-only directory without touching its contents.
    func ensure() throws {
        try withDirectory { _ in }
    }

    func read(_ name: String) throws -> Data? {
        try withDirectory { directory in
            let file = openat(directory, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            if file < 0 && errno == ENOENT { return nil }
            guard file >= 0 else { throw posixError() }
            defer { _ = close(file) }
            var info = stat()
            guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o600
            else { throw PrivateFileError.unsafeFile }
            guard (0...off_t(Self.maximumFileSize)).contains(info.st_size) else { throw PrivateFileError.invalidSize }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 8192)
            while true {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress, $0.count) }
                if count < 0 && errno == EINTR { continue }
                guard count >= 0 else { throw posixError() }
                if count == 0 { return data }
                guard data.count + count <= Self.maximumFileSize else { throw PrivateFileError.invalidSize }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
    }

    func write(_ data: Data, named name: String, replacing: Bool) throws {
        guard data.count <= Self.maximumFileSize else { throw PrivateFileError.invalidSize }
        try withDirectory { directory in
            let temporary = ".tmp-\(UUID().uuidString)"
            var file = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard file >= 0 else { throw posixError() }
            var published = false
            defer {
                if file >= 0 { _ = close(file) }
                if !published { _ = unlinkat(directory, temporary, 0) }
            }
            guard fchmod(file, 0o600) == 0 else { throw posixError() }
            try data.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                var offset = 0
                while offset < buffer.count {
                    let count = Darwin.write(file, base.advanced(by: offset), buffer.count - offset)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { throw posixError() }
                    offset += count
                }
            }
            guard fsync(file) == 0 else { throw posixError() }
            let closing = file
            file = -1
            guard close(closing) == 0 else { throw posixError() }
            let result = replacing
                ? renameat(directory, temporary, directory, name)
                : renameatx_np(directory, temporary, directory, name, UInt32(RENAME_EXCL))
            guard result == 0 else { throw posixError() }
            published = true
            guard fsync(directory) == 0 else { throw posixError() }
        }
    }
}
