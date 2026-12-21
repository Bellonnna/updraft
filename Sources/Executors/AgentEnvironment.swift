import Foundation

/// Where agent CLIs live and the environment to start them in.
///
/// An app launched from Finder or at login gets launchd's minimal PATH (`/usr/bin:/bin:…`), so CLIs installed through
/// nvm, pnpm, bun, Homebrew or `~/.local/bin` are invisible, and npm shims (`#!/usr/bin/env node`) fail even when
/// found by absolute path. We read PATH once from the user's login shell, then add the usual install folders.
public enum AgentEnvironment {
    /// Folders agent installers commonly use, tried after the login-shell PATH.
    static var fallbackDirs: [String] {
        let h = NSHomeDirectory()
        var dirs = ["\(h)/.local/bin", "\(h)/Library/pnpm", "\(h)/.yarn/bin", "\(h)/.bun/bin", "\(h)/.volta/bin",
                    "\(h)/.cargo/bin", "\(h)/.opencode/bin", "\(h)/.grok/bin", "\(h)/.npm-global/bin",
                    "/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin",
                    "/Applications/DeepSeek Harness.app/Contents/Resources/runtime/cli/bin"]
        // nvm: every installed node version's bin, newest first.
        let nvm = "\(h)/.nvm/versions/node"
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvm) {
            dirs += versions.sorted { $0.compare($1, options: .numeric) == .orderedDescending }.map { "\(nvm)/\($0)/bin" }
        }
        return dirs
    }

    private static let cache = Cache()

    /// PATH to search and to hand to child processes.
    public static var path: String { cache.path }

    /// Absolute path of the first of `names` found on `path`.
    public static func which(_ names: [String]) -> String? {
        let dirs = path.split(separator: ":").map(String.init)
        for name in names {
            for dir in dirs {
                let p = (dir as NSString).appendingPathComponent(name)
                if FileManager.default.isExecutableFile(atPath: p) { return p }
            }
        }
        return nil
    }

    /// The app's environment with the login-shell PATH, for spawning agents.
    public static func environment(extra: [String: String] = [:]) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = path
        for (k, v) in extra { env[k] = v }
        return env
    }

    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?
        var path: String {
            lock.withLock {
                if let value { return value }
                let v = Self.compute()
                value = v
                return v
            }
        }

        static func compute() -> String {
            var parts: [String] = []
            if let shell = loginShellPATH() { parts += shell.split(separator: ":").map(String.init) }
            parts += fallbackDirs
            parts += (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
            var seen = Set<String>()
            return parts.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
        }

        /// `$SHELL -ilc` prints PATH; bounded to 3 s so a slow shell profile cannot hang the app.
        static func loginShellPATH() -> String? {
            let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
            let p = Process()
            p.executableURL = URL(fileURLWithPath: shell)
            p.arguments = ["-ilc", "printf '__PATH__%s__END__' \"$PATH\""]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            p.standardInput = FileHandle.nullDevice
            do { try p.run() } catch { return nil }
            let deadline = Date().addingTimeInterval(3)
            while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
            if p.isRunning { p.terminate(); return nil }
            let s = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            guard let a = s.range(of: "__PATH__"), let b = s.range(of: "__END__", range: a.upperBound..<s.endIndex) else { return nil }
            return String(s[a.upperBound..<b.lowerBound])
        }
    }
}
