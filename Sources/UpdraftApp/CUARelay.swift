import Foundation
import CUA
import Darwin

/// `--serve-cua` mode: lets a local agent (opencode, Claude Code, …) use Updraft's CUA engine
/// while TCC still attributes it to Updraft. Each client that connects to the unix socket gets
/// its own bundled `updraft-cua-mcp` child (stdio MCP), relayed byte for byte.
///
/// Safety: the socket lives in a 0700 directory and is 0600; peers with another uid are
/// rejected; the server exits after `idleSeconds` with no client connected. Clients connect
/// with e.g. `nc -U "~/Library/Application Support/Updraft/cua.sock"`.
final class CUARelay: @unchecked Sendable {
    static var socketPath: String {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Updraft/cua.sock").path
    }

    private let exe: URL
    private let idleSeconds: Double
    private let log: (String) -> Void
    private let lock = NSLock()
    private var active = 0
    private var lastActivity = Date()

    private let onCursor: @Sendable (CUAStepEvent) -> Void

    init(exe: URL, idleSeconds: Double, log: @escaping (String) -> Void,
         onCursor: @escaping @Sendable (CUAStepEvent) -> Void = { _ in }) {
        self.exe = exe; self.idleSeconds = idleSeconds; self.log = log; self.onCursor = onCursor
    }

    /// Starts listening on a background thread. `onIdle` runs once the idle limit passes.
    func start(onIdle: @escaping @Sendable () -> Void) throws {
        signal(SIGPIPE, SIG_IGN)
        let path = Self.socketPath
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        chmod(dir, 0o700)
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw RelayError("socket() failed: \(errno)") }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { throw RelayError("socket path too long") }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: bytes)
            buf[bytes.count] = 0
        }
        let old = umask(0o177)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        umask(old)
        guard rc == 0, listen(fd, 4) == 0 else { close(fd); throw RelayError("bind/listen failed: \(errno)") }
        chmod(path, 0o600)
        log("listening on \(path) (idle exit \(Int(idleSeconds))s)")

        Thread { [self] in
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { continue }
                var uid = uid_t(), gid = gid_t()
                guard getpeereid(c, &uid, &gid) == 0, uid == getuid() else {
                    log("rejected peer uid=\(uid)"); close(c); continue
                }
                serve(c)
            }
        }.start()

        Thread { [self] in
            while true {
                Thread.sleep(forTimeInterval: 5)
                lock.lock()
                let idle = active == 0 && Date().timeIntervalSince(lastActivity) > idleSeconds
                lock.unlock()
                if idle { log("idle, exiting"); unlink(path); onIdle(); return }
            }
        }.start()
    }

    private func touch(_ delta: Int) {
        lock.lock(); active += delta; lastActivity = Date(); lock.unlock()
    }

    private func serve(_ c: Int32) {
        let p = Process()
        let input = Pipe(), output = Pipe()
        p.executableURL = exe
        p.standardInput = input
        p.standardOutput = output
        // The child reports CUA steps on stderr; we draw them as the agent cursor.
        let errors = Pipe()
        p.standardError = errors
        var env = ProcessInfo.processInfo.environment
        env["UPDRAFT_CURSOR_EVENTS"] = "1"
        p.environment = env
        do { try p.run() } catch { log("spawn failed: \(error)"); close(c); return }
        Thread { [self, onCursor] in
            let h = errors.fileHandleForReading
            var buffer = Data()
            var seen = 0, visible = 0
            defer { if seen > 0 { log("cursor events \(seen) (target visible \(visible))") } }
            while true {
                let d = h.availableData
                if d.isEmpty { break }
                buffer.append(d)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
                    buffer.removeSubrange(buffer.startIndex...nl)
                    guard line.hasPrefix(AgentCursorBridge.linePrefix),
                          let e = try? JSONDecoder().decode(CUAStepEvent.self,
                                                            from: Data(line.dropFirst(AgentCursorBridge.linePrefix.count).utf8))
                    else { continue }
                    if case .willDispatch = e.phase { seen += 1; if e.isVisible { visible += 1 } }
                    onCursor(e)
                }
            }
        }.start()
        touch(+1)
        log("client connected, child pid \(p.processIdentifier)")

        // socket -> child stdin
        Thread {
            var buf = [UInt8](repeating: 0, count: 65536)
            while true {
                let n = read(c, &buf, buf.count)
                if n <= 0 { break }
                if (try? input.fileHandleForWriting.write(contentsOf: Data(buf[0..<n]))) == nil { break }
            }
            // EOF lets the child close its engine and exit by itself; SIGTERM (handled the same way) after 1.5 s.
            try? input.fileHandleForWriting.close()
            let deadline = Date().addingTimeInterval(1.5)
            while p.isRunning, Date() < deadline { usleep(50_000) }
            if p.isRunning { p.terminate() }
        }.start()

        // child stdout -> socket
        Thread { [self] in
            let h = output.fileHandleForReading
            while true {
                let d = h.availableData
                if d.isEmpty { break }
                let ok = d.withUnsafeBytes { raw -> Bool in
                    var off = 0
                    while off < raw.count {
                        let n = write(c, raw.baseAddress! + off, raw.count - off)
                        if n <= 0 { return false }
                        off += n
                    }
                    return true
                }
                if !ok { break }
            }
            shutdown(c, SHUT_RDWR)
            close(c)
            if p.isRunning { p.terminate() }
            touch(-1)
            log("client disconnected")
        }.start()
    }
}

struct RelayError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}
