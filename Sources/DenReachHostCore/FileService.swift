import Crypto
import DenReachProtocol
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct SharedFolder: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var url: URL
    public init(id: String = UUID().uuidString, url: URL) { self.id = id; self.url = url }
}

/// Read-only access to folders the Mac's owner picked. Every path part is opened relative to its
/// parent without following links, so nothing outside a shared folder can be reached, even in a race.
public struct FileService: Sendable {
    public var folders: [SharedFolder]
    public init(folders: [SharedFolder]) { self.folders = folders }

    public var roots: [FileRoot] { folders.map { FileRoot(id: $0.id, name: $0.url.lastPathComponent) } }

    static func valid(_ part: String) -> Bool {
        !part.isEmpty && part != "." && part != ".." && !part.hasPrefix(".") && !part.contains("/") && !part.utf8.contains(0) && part.utf8.count <= 255
    }

    /// An open descriptor for `ref`. The caller closes it.
    private func open(_ ref: FileRef) throws -> Int32 {
        guard let root = folders.first(where: { $0.id == ref.root }) else { throw WireError(.notAllowed, "That folder isn’t shared any more.") }
        guard ref.path.count <= 64, ref.path.allSatisfy(Self.valid) else { throw WireError(.notAllowed, "That isn’t a valid path.") }
        // The owner chose the root, so it may itself be a link.
        var fd = systemOpen(root.url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw Self.error() }
        for (i, part) in ref.path.enumerated() {
            let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (i < ref.path.count - 1 ? O_DIRECTORY : 0)
            let next = openat(fd, part, flags)
            let e = errno
            close(fd)
            guard next >= 0 else { errno = e; throw Self.error() }
            fd = next
        }
        return fd
    }
    private func systemOpen(_ p: String, _ f: Int32) -> Int32 {
        #if canImport(Darwin)
        Darwin.open(p, f)
        #else
        Glibc.open(p, f)
        #endif
    }
    private static func error() -> WireError {
        switch errno {
        case ENOENT: WireError(.notFound, "It isn’t there any more.")
        case ELOOP, ENOTDIR: WireError(.notAllowed, "Links aren’t followed.")
        case EACCES, EPERM: WireError(.permission, "The Mac wouldn’t allow it. Check DenReach in Privacy & Security, Files and Folders.")
        default: WireError(.failed, "The Mac couldn’t open it.")
        }
    }

    private static func info(_ s: stat) -> (kind: mode_t, size: Int64, modified: Double, version: String) {
        #if canImport(Darwin)
        let m = s.st_mtimespec
        #else
        let m = s.st_mtim
        #endif
        return (s.st_mode & S_IFMT, Int64(s.st_size), Double(m.tv_sec) + Double(m.tv_nsec) / 1e9, "\(s.st_dev)-\(s.st_ino)-\(s.st_size)-\(m.tv_sec).\(m.tv_nsec)")
    }

    /// Newest first. Hidden files, links and special files are left out.
    public func list(_ ref: FileRef) throws -> [FileEntry] {
        let fd = try open(ref)
        guard let dir = fdopendir(fd) else { close(fd); throw Self.error() }
        defer { closedir(dir) }
        var out: [FileEntry] = []
        while let e = readdir(dir) {
            let name = withUnsafePointer(to: &e.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: e.pointee.d_name)) { String(cString: $0) }
            }
            guard Self.valid(name) else { continue }
            var s = stat()
            guard fstatat(dirfd(dir), name, &s, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let i = Self.info(s)
            guard i.kind == S_IFREG || i.kind == S_IFDIR else { continue }
            out.append(FileEntry(name: name, folder: i.kind == S_IFDIR, size: i.kind == S_IFDIR ? 0 : i.size, modified: i.modified))
            if out.count >= 5000 { break }
        }
        return out.sorted { $0.modified > $1.modified }
    }

    /// Sends the file from `offset` in pieces and returns the SHA-256 of all of it.
    public func read(_ r: FileRead, started: (FileStart) -> Void, chunk: (Data) async throws -> Void) async throws -> String {
        let fd = try open(r.file)
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var s = stat()
        guard fstat(fd, &s) == 0 else { throw Self.error() }
        let i = Self.info(s)
        guard i.kind == S_IFREG else { throw WireError(.unsupported, "Folders can’t be downloaded. Compress it on the Mac first.") }
        if let v = r.version, v != i.version { throw WireError(.changed, "The file has changed on the Mac.") }
        guard r.offset >= 0, r.offset <= i.size else { throw WireError(.changed, "The file has changed on the Mac.") }
        started(FileStart(size: i.size, version: i.version))
        var hash = SHA256(), at: Int64 = 0
        while at < i.size, let d = try h.read(upToCount: Int(min(128 << 10, i.size - at))), !d.isEmpty {
            try Task.checkCancellation()
            hash.update(data: d)
            let skip = max(0, min(Int64(d.count), r.offset - at))
            if skip < d.count { try await chunk(Data(d.dropFirst(Int(skip)))) }
            at += Int64(d.count)
        }
        guard fstat(fd, &s) == 0, Self.info(s).version == i.version, at == i.size else { throw WireError(.changed, "The file changed while it was being sent.") }
        return Data(hash.finalize()).hex
    }
}
