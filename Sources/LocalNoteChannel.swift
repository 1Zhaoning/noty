import CryptoKit
import Darwin
import Foundation

/// A private Unix socket keeps the running app as the only note writer.
enum LocalNoteChannel {
    private static let maximumBytes = 4 * 1024 * 1024
    static let directory: String = {
        let homeKey = SHA256.hash(data: Data(Paths.support.standardizedFileURL.path.utf8))
            .prefix(8).map { String(format: "%02x", $0) }.joined()
        return "/tmp/noty-\(geteuid())-\(homeKey)"
    }()
    static let socketPath = directory + "/notes.sock"

    static func prepareDirectory() throws {
        guard mkdir(directory, 0o700) == 0 || errno == EEXIST else { throw systemError() }
        var info = stat()
        guard lstat(directory, &info) == 0 else { throw systemError() }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            throw NoteToolError("Noty's local channel directory is not private to this user.")
        }
    }

    static func openSocket() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw systemError() }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        return fd
    }

    static func withAddress<T>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        address.sun_len = UInt8(length)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: socketPath.utf8) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, length) }
        }
    }

    static func configure(_ fd: Int32) throws {
        var on: Int32 = 1
        var timeout = timeval(tv_sec: 15, tv_usec: 0)
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout.size(ofValue: on))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0
        else { throw systemError() }
    }

    static func verifyPeer(_ fd: Int32) throws {
        var uid = uid_t()
        var gid = gid_t()
        guard getpeereid(fd, &uid, &gid) == 0 else { throw systemError() }
        guard uid == geteuid() else { throw NoteToolError("Noty's local channel belongs to another user.") }
    }

    static func receive(_ fd: Int32) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: 8192)
        var data = Data()
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count == 0 { return data }
            if count < 0 {
                if errno == EINTR { continue }
                throw systemError()
            }
            guard data.count + count <= maximumBytes else { throw NoteToolError("Noty message exceeds 4 MB.") }
            data.append(contentsOf: buffer.prefix(count))
        }
    }

    static func send(_ data: Data, to fd: Int32) throws {
        guard data.count <= maximumBytes else { throw NoteToolError("Noty message exceeds 4 MB.") }
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = write(fd, base.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw systemError() }
                offset += count
            }
        }
    }

    static func systemError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func connectToApp() throws -> Int32 {
        let fd = try openSocket()
        do {
            guard withAddress({ Darwin.connect(fd, $0, $1) }) == 0 else { throw systemError() }
            try verifyPeer(fd)
            try configure(fd)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private static func runningConnection() throws -> Int32 {
        do { return try connectToApp() }
        catch let error as POSIXError where error.code == .ENOENT || error.code == .ECONNREFUSED {
            let bundle = Bundle.main.bundleURL
            guard bundle.pathExtension == "app" else { throw NoteToolError("Open Noty and try again.") }
            let launcher = Process()
            launcher.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            launcher.arguments = ["-g", bundle.path]
            launcher.standardOutput = FileHandle.nullDevice
            launcher.standardError = FileHandle.nullDevice
            try launcher.run()
            for _ in 0..<60 {
                Thread.sleep(forTimeInterval: 0.1)
                do { return try connectToApp() }
                catch let retry as POSIXError where retry.code == .ENOENT || retry.code == .ECONNREFUSED { continue }
            }
            throw NoteToolError("Noty's local service is unavailable. Check that the Noty app is running.")
        }
    }

    static func call(_ request: NoteToolRequest) throws -> Data {
        let fd = try runningConnection()
        defer { close(fd) }
        try send(JSONEncoder().encode(request), to: fd)
        guard shutdown(fd, SHUT_WR) == 0 else { throw systemError() }
        return try receive(fd)
    }
}

final class LocalNoteServer {
    private let source: DispatchSourceRead

    init(handle: @escaping (NoteToolRequest) throws -> NoteToolResult) throws {
        try LocalNoteChannel.prepareDirectory()
        // Hold the lock until the listening socket is closed. A fresh app can
        // then remove the stale socket left by an unexpected exit.
        let lock = open(LocalNoteChannel.directory + "/owner.lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw LocalNoteChannel.systemError() }
        var ready = false
        defer { if !ready { close(lock) } }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw LocalNoteChannel.systemError() }
        if unlink(LocalNoteChannel.socketPath) != 0 && errno != ENOENT { throw LocalNoteChannel.systemError() }
        let listener = try LocalNoteChannel.openSocket()
        defer { if !ready { close(listener) } }
        guard LocalNoteChannel.withAddress({ bind(listener, $0, $1) }) == 0,
              listen(listener, 8) == 0,
              fcntl(listener, F_SETFL, O_NONBLOCK) == 0 else { throw LocalNoteChannel.systemError() }

        source = DispatchSource.makeReadSource(fileDescriptor: listener,
                                               queue: DispatchQueue(label: "app.noty.local-notes"))
        source.setEventHandler {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            defer { close(fd) }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            _ = fcntl(fd, F_SETFL, 0)
            do {
                try LocalNoteChannel.configure(fd)
                try LocalNoteChannel.verifyPeer(fd)
                let data = try LocalNoteChannel.receive(fd)
                let request = try JSONDecoder().decode(NoteToolRequest.self, from: data)
                let result = try DispatchQueue.main.sync { try handle(request) }
                try LocalNoteChannel.send(JSONEncoder().encode(result), to: fd)
            } catch {
                if let reply = try? JSONEncoder().encode(NoteToolResult(error: error.localizedDescription)) {
                    try? LocalNoteChannel.send(reply, to: fd)
                }
            }
        }
        source.setCancelHandler {
            close(listener)
            unlink(LocalNoteChannel.socketPath)
            close(lock)
        }
        ready = true
        source.resume()
    }

    deinit { source.cancel() }
}
