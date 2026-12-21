import Foundation

/// Newline-delimited JSON over a Unix socket in the per-user temp directory.
///
/// Request:  `{"args": ["focus", "down"], "input": "optional stdin text"}`
/// Response: `{"ok": true, "result": ...}` or `{"ok": false, "error": "..."}`
/// `subscribe` keeps the connection open and streams one JSON event per line.
enum IPC {
    static var socketPath: String {
        if let p = ProcessInfo.processInfo.environment["TESSERA_SOCKET"], !p.isEmpty { return p }
        // The per-user Darwin temp dir is private to this user (0700), unlike /tmp.
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let n = confstr(_CS_DARWIN_USER_TEMP_DIR, &buf, buf.count)
        let dir = n > 0 ? String(cString: buf) : NSTemporaryDirectory()
        return (dir.hasSuffix("/") ? dir : dir + "/") + "tessera.sock"
    }

    static func encode(_ obj: Any, pretty: Bool = false) -> Data {
        var opts: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        if pretty { opts.insert(.prettyPrinted) }
        return (try? JSONSerialization.data(withJSONObject: obj, options: opts)) ?? Data("{}".utf8)
    }

    static func address(_ path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return addr
    }

    static func connect(_ path: String) -> Int32? {
        signal(SIGPIPE, SIG_IGN) // a vanished peer is an error return, never a crash
        guard var addr = address(path) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        if !ok { close(fd); return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            var off = 0
            while off < raw.count {
                let n = write(fd, raw.baseAddress! + off, raw.count - off)
                if n <= 0 { return false }
                off += n
            }
            return true
        }
    }

    /// Read one line (without the newline). Nil on EOF or error.
    static func readLine(_ fd: Int32, buffer: inout Data, limit: Int = 8 << 20) -> Data? {
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer = Data(buffer[(nl + 1)...])
                return Data(line)
            }
            guard buffer.count < limit else { return nil }
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { return buffer.isEmpty ? nil : { defer { buffer = Data() }; return buffer }() }
            buffer.append(chunk, count: n)
        }
    }
}

/// One client connection, used from the main thread.
final class Connection {
    let fd: Int32
    private var closed = false
    init(fd: Int32) { self.fd = fd }

    /// Send a final reply and close.
    func reply(_ obj: [String: Any]) {
        _ = send(obj)
        close()
    }

    /// Send one line. Returns false (and closes) if the client went away.
    @discardableResult
    func send(_ obj: [String: Any]) -> Bool {
        guard !closed else { return false }
        var d = IPC.encode(obj)
        d.append(0x0A)
        if !IPC.writeAll(fd, d) { close(); return false }
        return true
    }

    func close() {
        guard !closed else { return }
        closed = true
        Darwin.close(fd)
    }

    var isClosed: Bool { closed }
}

final class IPCServer {
    typealias Handler = (_ args: [String], _ input: String?, _ conn: Connection) -> Void

    let path: String
    private let handler: Handler
    private var listenFD: Int32 = -1
    private var source: DispatchSourceRead?
    private let queue = DispatchQueue(label: "tessera.ipc", attributes: .concurrent)

    init(path: String = IPC.socketPath, handler: @escaping Handler) {
        self.path = path; self.handler = handler
    }

    enum StartError: Error, CustomStringConvertible {
        case alreadyRunning(String), failed(String)
        var description: String {
            switch self {
            case .alreadyRunning(let p): return "another Tessera is already listening on \(p)"
            case .failed(let m): return m
            }
        }
    }

    func start() throws {
        signal(SIGPIPE, SIG_IGN)
        if let fd = IPC.connect(path) { close(fd); throw StartError.alreadyRunning(path) }
        unlink(path) // stale socket from a previous run
        guard var addr = IPC.address(path) else { throw StartError.failed("socket path too long: \(path)") }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw StartError.failed("socket(): \(String(cString: strerror(errno)))") }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 }
        }
        guard bound else { close(fd); throw StartError.failed("bind \(path): \(String(cString: strerror(errno)))") }
        chmod(path, 0o600)
        guard listen(fd, 32) == 0 else { close(fd); throw StartError.failed("listen: \(String(cString: strerror(errno)))") }
        listenFD = fd

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.accept() }
        src.resume()
        source = src
    }

    func stop() {
        source?.cancel()
        if listenFD >= 0 { close(listenFD); unlink(path) }
    }

    private func accept() {
        let c = Darwin.accept(listenFD, nil, nil)
        guard c >= 0 else { return }
        var one: Int32 = 1
        setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var stv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(c, SOL_SOCKET, SO_SNDTIMEO, &stv, socklen_t(MemoryLayout<timeval>.size))
        queue.async { [handler] in
            var buf = Data()
            let conn = Connection(fd: c)
            guard let line = IPC.readLine(c, buffer: &buf),
                  let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let args = obj["args"] as? [String] else {
                DispatchQueue.main.async { conn.reply(["ok": false, "error": "malformed request"]) }
                return
            }
            let input = obj["input"] as? String
            DispatchQueue.main.async { handler(args, input, conn) }
        }
    }
}

/// Client side, used by the `tessera` CLI.
enum IPCClient {
    enum Failure: Error { case notRunning, broken }

    static func request(_ args: [String], input: String? = nil) throws -> [String: Any] {
        guard let fd = IPC.connect(IPC.socketPath) else { throw Failure.notRunning }
        defer { close(fd) }
        var req: [String: Any] = ["args": args]
        if let input { req["input"] = input }
        var d = IPC.encode(req); d.append(0x0A)
        guard IPC.writeAll(fd, d) else { throw Failure.broken }
        var buf = Data()
        guard let line = IPC.readLine(fd, buffer: &buf),
              let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { throw Failure.broken }
        return obj
    }

    /// Stream lines to `onLine` until the server closes the connection.
    static func stream(_ args: [String], onLine: (Data) -> Void) throws {
        guard let fd = IPC.connect(IPC.socketPath) else { throw Failure.notRunning }
        defer { close(fd) }
        var d = IPC.encode(["args": args]); d.append(0x0A)
        guard IPC.writeAll(fd, d) else { throw Failure.broken }
        var buf = Data()
        while let line = IPC.readLine(fd, buffer: &buf) { onLine(line) }
    }
}
