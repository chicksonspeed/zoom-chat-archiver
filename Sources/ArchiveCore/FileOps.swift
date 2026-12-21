import CryptoKit
import Darwin
import Foundation

public enum Hash {
    private static let hexDigits = Array("0123456789abcdef".utf8)

    public static func sha256Hex(_ data: Data) -> String {
        hex(SHA256.hash(data: data))
    }

    public static func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        var out = [UInt8]()
        out.reserveCapacity(64)
        for b in bytes {
            out.append(hexDigits[Int(b >> 4)])
            out.append(hexDigits[Int(b & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Inverse of `hex`; nil for malformed input.
    public static func bytes(fromHex s: String) -> Data? {
        let u = Array(s.utf8)
        guard u.count % 2 == 0 else { return nil }
        func v(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 97...102: return c - 87
            case 65...70: return c - 55
            default: return nil
            }
        }
        var d = Data(capacity: u.count / 2)
        var i = 0
        while i < u.count {
            guard let hi = v(u[i]), let lo = v(u[i + 1]) else { return nil }
            d.append(hi << 4 | lo)
            i += 2
        }
        return d
    }

    public static func sha256Hex(_ string: String) -> String {
        sha256Hex(Data(string.utf8))
    }
}

public enum ArchiveError: Error, CustomStringConvertible, Equatable {
    case io(String)
    case alreadyExists(String)
    case verificationFailed(String)
    case invariantViolated(String)
    case locked(String)
    case database(String)

    public var description: String {
        switch self {
        case .io(let s): return "I/O error: \(s)"
        case .alreadyExists(let s): return "Refusing to overwrite existing file: \(s)"
        case .verificationFailed(let s): return "Verification failed: \(s)"
        case .invariantViolated(let s): return "Archive invariant violated: \(s)"
        case .locked(let s): return "Archive is in use by another process: \(s)"
        case .database(let s): return "Database error: \(s)"
        }
    }
}

/// Identity of a file version as far as `stat` can tell. Used to detect writes in progress.
public struct FileStat: Equatable, Sendable {
    public var size: Int64
    public var mtimeNanos: Int64
    public var inode: UInt64
    public var device: Int32
    public var birthtime: Date

    public var mtime: Date { Date(timeIntervalSince1970: Double(mtimeNanos) / 1_000_000_000) }

    public static func of(_ url: URL) -> FileStat? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return FileStat(
            size: Int64(st.st_size),
            mtimeNanos: Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec),
            inode: UInt64(st.st_ino),
            device: Int32(st.st_dev),
            birthtime: Date(timeIntervalSince1970: Double(st.st_birthtimespec.tv_sec))
        )
    }

    /// Same version of the same file (birthtime deliberately excluded).
    public func sameVersion(as other: FileStat) -> Bool {
        size == other.size && mtimeNanos == other.mtimeNanos && inode == other.inode && device == other.device
    }
}

public enum FileOps {
    public enum StableRead {
        case ok(Data, FileStat)
        case unstable
        case missing
        case failed(String)
    }

    /// stat → read → stat. If anything moved in between, the read is discarded.
    public static func readStable(_ url: URL) -> StableRead {
        guard let before = FileStat.of(url) else {
            return FileManager.default.fileExists(atPath: url.path) ? .failed("cannot stat \(url.path): \(String(cString: strerror(errno)))") : .missing
        }
        let data: Data
        do {
            data = try Data(contentsOf: url, options: [.uncached])
        } catch {
            return .failed("cannot read \(url.path): \(error.localizedDescription)")
        }
        guard let after = FileStat.of(url) else { return .unstable }
        guard before.sameVersion(as: after), Int64(data.count) == after.size else { return .unstable }
        return .ok(data, after)
    }

    /// Writes `data` to a new file at `destination`. Never overwrites: fails if the destination exists.
    /// Procedure: exclusive temp file → fsync → re-read + hash compare → renamex_np(RENAME_EXCL)
    /// → chmod 0444 → optional uchg flag.
    @discardableResult
    public static func createImmutableFile(_ data: Data, at destination: URL, expectedSHA256: String? = nil, lock: Bool) throws -> String {
        let expected = expectedSHA256 ?? Hash.sha256Hex(data)
        guard Hash.sha256Hex(data) == expected else {
            throw ArchiveError.verificationFailed("in-memory bytes do not match expected hash for \(destination.lastPathComponent)")
        }
        let dir = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) {
            throw ArchiveError.alreadyExists(destination.path)
        }
        let temp = dir.appendingPathComponent(".tmp-\(UUID().uuidString)")
        try writeExclusive(data, to: temp, mode: 0o600)
        do {
            let copied = try Data(contentsOf: temp, options: [.uncached])
            guard Hash.sha256Hex(copied) == expected else {
                throw ArchiveError.verificationFailed("copied bytes differ from source for \(destination.lastPathComponent)")
            }
            guard renamex_np(temp.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
                let e = errno
                if e == EEXIST { throw ArchiveError.alreadyExists(destination.path) }
                throw ArchiveError.io("rename to \(destination.path): \(String(cString: strerror(e)))")
            }
        } catch {
            unlink(temp.path)
            throw error
        }
        fsyncDirectory(dir)
        chmod(destination.path, 0o444)
        if lock { setLocked(destination, true) }
        return expected
    }

    /// For derived files (master, reports): write temp then atomically replace.
    public static func atomicReplace(_ data: Data, at destination: URL) throws {
        let dir = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let temp = dir.appendingPathComponent(".tmp-\(UUID().uuidString)")
        try writeExclusive(data, to: temp, mode: 0o644)
        guard rename(temp.path, destination.path) == 0 else {
            let e = errno
            unlink(temp.path)
            throw ArchiveError.io("replace \(destination.path): \(String(cString: strerror(e)))")
        }
        fsyncDirectory(dir)
    }

    /// Append-only write. Opens with O_APPEND so existing bytes are never rewritten.
    public static func append(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard fd >= 0 else { throw ArchiveError.io("open \(url.path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        try writeAll(fd: fd, data: data, path: url.path)
        fsync(fd)
    }

    public static func setLocked(_ url: URL, _ locked: Bool) {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return }
        var flags = st.st_flags
        if locked { flags |= UInt32(UF_IMMUTABLE) } else { flags &= ~UInt32(UF_IMMUTABLE) }
        chflags(url.path, flags)
    }

    public static func isLocked(_ url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return st.st_flags & UInt32(UF_IMMUTABLE) != 0
    }

    public static func isWritable(_ url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return st.st_mode & 0o222 != 0
    }

    /// Test/maintenance helper: clear uchg recursively so a directory can be removed.
    public static func unlockTree(_ root: URL) {
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return }
        setLocked(root, false)
        for case let u as URL in e { setLocked(u, false) }
    }

    // MARK: private

    private static func writeExclusive(_ data: Data, to url: URL, mode: mode_t) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, mode)
        guard fd >= 0 else { throw ArchiveError.io("create \(url.path): \(String(cString: strerror(errno)))") }
        do {
            try writeAll(fd: fd, data: data, path: url.path)
            guard fsync(fd) == 0 else { throw ArchiveError.io("fsync \(url.path): \(String(cString: strerror(errno)))") }
            close(fd)
        } catch {
            close(fd)
            unlink(url.path)
            throw error
        }
    }

    private static func writeAll(fd: Int32, data: Data, path: String) throws {
        try data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < buf.count {
                let n = write(fd, buf.baseAddress! + offset, buf.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw ArchiveError.io("write \(path): \(String(cString: strerror(errno)))")
                }
                offset += n
            }
        }
    }

    private static func fsyncDirectory(_ dir: URL) {
        let fd = open(dir.path, O_RDONLY)
        if fd >= 0 { fsync(fd); close(fd) }
    }
}

/// Exclusive advisory lock so two app instances never write the same archive.
public final class ProcessLock {
    private let fd: Int32

    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        fd = open(url.path, O_RDWR | O_CREAT, 0o644)
        guard fd >= 0 else { throw ArchiveError.io("open lock \(url.path)") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw ArchiveError.locked(url.deletingLastPathComponent().deletingLastPathComponent().path)
        }
    }

    deinit {
        flock(fd, LOCK_UN)
        close(fd)
    }
}
