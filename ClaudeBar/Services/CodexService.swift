import Foundation

/// Reads Codex (ChatGPT plan) rate limits and manages the Codex sign-in.
///
/// Sources, in order:
/// 1. ChatGPT's usage endpoint with the token Codex keeps in ~/.codex/auth.json (one HTTPS call).
/// 2. The Codex CLI's app server (`codex app-server`). Codex reads its own login wherever it
///    keeps it (auth.json, the macOS Keychain, or its encrypted store), renews expired tokens,
///    and returns rate limits in its own stable format. Spawning it costs more than an HTTPS
///    call, so it runs at most every few minutes unless you refresh by hand.
/// 3. The newest rate-limit snapshot Codex writes into its session logs.
///
/// Signing in and out also goes through the app server, so Codex stores the tokens exactly as
/// `codex login` would. ClaudeBar never writes Codex's credentials itself.
@MainActor
final class CodexService {
    enum Source { case live, appServer, log }

    enum Account: Equatable {
        case unknown
        case signedIn(email: String?, plan: String?)
        /// Codex is signed in with an API key; plan rate limits need a ChatGPT sign-in.
        case apiKey
        case signedOut
        case cliMissing
    }

    private let codexHome = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".codex", isDirectory: true)

    var log: (String) -> Void = { _ in }

    /// What the app server last said about the Codex sign-in.
    private(set) var account: Account = .unknown

    /// True when ~/.codex/auth.json exists. With Codex set to keep its login in the Keychain
    /// this is false even when signed in, so prefer `account` once it's known.
    var hasAuthFile: Bool {
        FileManager.default.fileExists(atPath: codexHome.appendingPathComponent("auth.json").path)
    }

    // MARK: - Usage

    /// False after the direct call fails in a way retrying won't fix (expired token, no
    /// auth.json, unexpected response). An app-server read can renew the token, so a
    /// successful one turns the direct call back on.
    private var directUsable = true
    private var lastAppServer: (usage: CodexUsage, date: Date)?
    private var nextAppServerAttempt = Date.distantPast
    private var lastAppServerAttempt = Date.distantPast
    private static let appServerInterval: TimeInterval = 5 * 60
    /// Even a manual refresh (or the startup retries) won't start Codex more often than this.
    private static let appServerMinGap: TimeInterval = 30

    func fetchUsage(userInitiated: Bool) async -> (usage: CodexUsage, source: Source)? {
        if directUsable || userInitiated {
            switch await fetchLive() {
            case .usage(let usage):
                directUsable = true
                return (usage, .live)
            case .unusable:
                directUsable = false
            case .failed:
                break
            }
        }
        if let usage = await fetchViaAppServer(force: userInitiated) { return (usage, .appServer) }
        if let snapshot = await readLatestSnapshot() { return (snapshot, .log) }
        return nil
    }

    // MARK: - Live (direct HTTPS)

    private enum LiveResult {
        case usage(CodexUsage)
        /// Won't work until the token or response changes
        case unusable
        /// Network trouble or a server error; worth trying again next tick
        case failed
    }

    private func fetchLive() async -> LiveResult {
        guard let data = try? Data(contentsOf: codexHome.appendingPathComponent("auth.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = json["tokens"] as? [String: Any],
              let accessToken = tokens["access_token"] as? String,
              let url = URL(string: "https://chatgpt.com/backend-api/wham/usage")
        else {
            log("live: no ChatGPT token in ~/.codex/auth.json")
            return .unusable
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        if let accountId = tokens["account_id"] as? String {
            request.setValue(accountId, forHTTPHeaderField: "ChatGPT-Account-Id")
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("ClaudeBar", forHTTPHeaderField: "User-Agent")

        guard let (body, response) = try? await URLSession.shared.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode
        else { log("live: network error"); return .failed }
        guard status == 200 else {
            log("live: HTTP \(status)")
            return status == 401 || status == 403 ? .unusable : .failed
        }
        guard let usage = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let limits = usage["rate_limit"] as? [String: Any]
        else { log("live: unexpected response"); return .unusable }

        let bars = [("primary_window", "5-hour limit"), ("secondary_window", "Weekly limit")]
            .compactMap { key, fallback -> UsageBar? in
                guard let window = limits[key] as? [String: Any] else { return nil }
                let minutes = (window["limit_window_seconds"] as? NSNumber).map { $0.doubleValue / 60 }
                return Self.bar(label: Self.windowLabel(minutes: minutes, fallback: fallback),
                                usedPercent: window["used_percent"],
                                resetAt: window["reset_at"])
            }
        guard !bars.isEmpty else { log("live: no limit windows in response"); return .unusable }
        return .usage(CodexUsage(bars: bars,
                                 plan: usage["plan_type"] as? String,
                                 limitReached: limits["limit_reached"] as? Bool ?? false,
                                 snapshotDate: nil))
    }

    // MARK: - App server

    private var cachedCLI: URL?

    /// Where the Codex CLI is, from the Settings override or the usual install places.
    func cliURL() async -> URL? {
        if let override = CodexCLI.overridePath {
            return FileManager.default.isExecutableFile(atPath: override) ? URL(fileURLWithPath: override) : nil
        }
        if let cachedCLI, FileManager.default.isExecutableFile(atPath: cachedCLI.path) { return cachedCLI }
        cachedCLI = await CodexCLI.locate()
        return cachedCLI
    }

    /// Call after the CLI path setting changes.
    func resetCLI() {
        cachedCLI = nil
        nextAppServerAttempt = .distantPast
        lastAppServerAttempt = .distantPast
    }

    private func connect() async throws -> CodexRPCConnection {
        guard let cli = await cliURL() else {
            account = .cliMissing
            throw CodexRPCError.cliMissing
        }
        return try await CodexRPCConnection.open(executable: cli)
    }

    private func fetchViaAppServer(force: Bool) async -> CodexUsage? {
        if !force, let last = lastAppServer, Date().timeIntervalSince(last.date) < Self.appServerInterval {
            return last.usage
        }
        guard force || Date() >= nextAppServerAttempt else { return nil }
        guard Date().timeIntervalSince(lastAppServerAttempt) >= Self.appServerMinGap else { return lastAppServer?.usage }
        lastAppServerAttempt = Date()
        nextAppServerAttempt = Date().addingTimeInterval(Self.appServerInterval)

        do {
            let connection = try await connect()
            defer { connection.close() }
            try await readAccount(on: connection)
            guard case .signedIn = account else {
                log("app server: \(account == .apiKey ? "signed in with an API key, not ChatGPT" : "not signed in")")
                return nil
            }
            let result = try await connection.request("account/rateLimits/read")
            guard let dict = result as? [String: Any], let usage = Self.usage(fromRateLimits: dict) else {
                log("app server: no rate-limit windows in response")
                return nil
            }
            lastAppServer = (usage, Date())
            directUsable = hasAuthFile   // Codex may have just renewed the token in auth.json
            return usage
        } catch {
            log("app server: \(error.localizedDescription)")
            // e.g. "Your access token could not be refreshed because your refresh token has
            // expired. Please log out and sign in again."
            if case CodexRPCError.server(let message) = error, message.lowercased().contains("sign in again") {
                account = .signedOut
            }
            return nil
        }
    }

    /// Asks Codex whether it's signed in. Doesn't fetch usage.
    func refreshAccount() async {
        do {
            let connection = try await connect()
            defer { connection.close() }
            try await readAccount(on: connection)
        } catch {
            log("account: \(error.localizedDescription)")
        }
    }

    private func readAccount(on connection: CodexRPCConnection) async throws {
        let result = try await connection.request("account/read", params: ["refreshToken": false])
        let info = (result as? [String: Any])?["account"] as? [String: Any]
        switch info?["type"] as? String {
        case "chatgpt":
            account = .signedIn(email: info?["email"] as? String, plan: info?["planType"] as? String)
        case "apiKey":
            account = .apiKey
        case nil:
            account = .signedOut
        case let other?:
            // Bedrock, gateways and the like: signed in, but not to a ChatGPT plan
            account = .signedIn(email: nil, plan: other)
        }
    }

    // MARK: - Sign in / out

    private var login: (connection: CodexRPCConnection, id: String?, signal: LoginSignal)?

    /// Runs Codex's own ChatGPT sign-in. Codex listens on a local callback port, `openURL`
    /// opens its sign-in page in the browser, and Codex saves the tokens to its usual store.
    /// Returns an error message, or nil on success.
    func signIn(openURL: (URL) -> Void) async -> String? {
        guard login == nil else { return "A Codex sign-in is already in progress" }
        let connection: CodexRPCConnection
        do { connection = try await connect() } catch { return error.localizedDescription }

        let signal = LoginSignal()
        connection.setHandlers(
            notification: { method, params in
                guard method == "account/login/completed" else { return }
                if params["success"] as? Bool == true {
                    signal.finish(.success)
                } else {
                    signal.finish(.failure(params["error"] as? String ?? "Sign-in didn't finish"))
                }
            },
            closed: { signal.finish(.failure("Codex stopped before sign-in finished")) }
        )
        login = (connection, nil, signal)
        defer {
            connection.close()
            login = nil
        }

        do {
            let result = try await connection.request("account/login/start", params: ["type": "chatgpt"])
            guard let dict = result as? [String: Any],
                  let urlString = dict["authUrl"] as? String,
                  let url = URL(string: urlString)
            else { return "Codex didn't return a sign-in link" }
            login?.id = dict["loginId"] as? String
            log("sign-in: opened browser")
            openURL(url)
        } catch {
            return error.localizedDescription
        }

        switch await signal.wait(timeout: 10 * 60) {
        case .success:
            await readAccountQuietly(on: connection)
            lastAppServer = nil
            nextAppServerAttempt = .distantPast
            lastAppServerAttempt = .distantPast
            directUsable = true
            return nil
        case .failure(let message):
            return message
        }
    }

    func cancelSignIn() {
        guard let login else { return }
        let connection = login.connection
        if let id = login.id {
            Task { _ = try? await connection.request("account/login/cancel", params: ["loginId": id], timeout: 5) }
        }
        login.signal.finish(.failure("Sign-in cancelled"))
    }

    /// Signs Codex out on this Mac (the Codex CLI and app share this login).
    func signOut() async -> String? {
        do {
            let connection = try await connect()
            defer { connection.close() }
            _ = try await connection.request("account/logout")
            account = .signedOut
            lastAppServer = nil
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func readAccountQuietly(on connection: CodexRPCConnection) async {
        do { try await readAccount(on: connection) } catch { log("account: \(error.localizedDescription)") }
    }

    /// App-server rate limits: prefer the `codex` bucket, fall back to the single-bucket view.
    private nonisolated static func usage(fromRateLimits result: [String: Any]) -> CodexUsage? {
        let byId = result["rateLimitsByLimitId"] as? [String: Any]
        guard let snapshot = (byId?["codex"] as? [String: Any]) ?? (result["rateLimits"] as? [String: Any])
        else { return nil }
        let bars = [("primary", "5-hour limit"), ("secondary", "Weekly limit")]
            .compactMap { key, fallback -> UsageBar? in
                guard let window = snapshot[key] as? [String: Any] else { return nil }
                let minutes = (window["windowDurationMins"] as? NSNumber)?.doubleValue
                return bar(label: windowLabel(minutes: minutes, fallback: fallback),
                           usedPercent: window["usedPercent"],
                           resetAt: window["resetsAt"])
            }
        guard !bars.isEmpty else { return nil }
        return CodexUsage(bars: bars,
                          plan: snapshot["planType"] as? String,
                          limitReached: snapshot["rateLimitReachedType"] is String || bars.contains { $0.percentage >= 100 },
                          snapshotDate: nil)
    }

    // MARK: - Session-log fallback

    /// Session logs can be hundreds of MB; only the tail is read.
    private nonisolated static let tailBytes = 4 * 1024 * 1024

    /// Newest session log from the last full scan. Walking ~/.codex/sessions every minute is
    /// wasteful, so the tree is rescanned at most every `logRescanInterval`.
    private var cachedLogFile: URL?
    private var lastLogScan = Date.distantPast
    private static let logRescanInterval: TimeInterval = 10 * 60

    private func readLatestSnapshot() async -> CodexUsage? {
        let sessions = codexHome.appendingPathComponent("sessions", isDirectory: true)
        let rescan = cachedLogFile == nil || Date().timeIntervalSince(lastLogScan) > Self.logRescanInterval
        let cached = cachedLogFile
        let task = Task.detached(priority: .utility) { () -> (file: URL?, usage: CodexUsage?) in
            // Long-running sessions keep appending to the file in the folder of the day they
            // started, so pick the newest file by modification date rather than by path.
            guard let file = rescan ? Self.newestLogFile(in: sessions) : cached else { return (nil, nil) }
            return (file, Self.lastSnapshot(in: file))
        }
        let (file, result) = await task.value
        if rescan {
            cachedLogFile = file
            lastLogScan = Date()
        } else if result == nil {
            cachedLogFile = nil   // cached file vanished or has no snapshot; rescan next time
        }
        if result == nil { log("log: no rate-limit snapshot found") }
        return result
    }

    private nonisolated static func newestLogFile(in dir: URL) -> URL? {
        guard let enumerator = FileManager.default.enumerator(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
        ) else { return nil }
        var newest: (url: URL, date: Date)?
        for case let url as URL in enumerator where url.pathExtension == "jsonl" {
            guard let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            else { continue }
            if newest == nil || date > newest!.date { newest = (url, date) }
        }
        return newest?.url
    }

    private nonisolated static func lastSnapshot(in file: URL) -> CodexUsage? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let offset = size > UInt64(tailBytes) ? size - UInt64(tailBytes) : 0
        guard (try? handle.seek(toOffset: offset)) != nil,
              let data = try? handle.readToEnd()
        else { return nil }

        // Each line is a JSON event; token_count events carry payload.rate_limits. Model-specific
        // buckets (e.g. "codex-spark") and entries without windows are skipped, so the newest
        // plan-wide snapshot wins whatever its limit_id is called.
        let marker = Data(#""rate_limits""#.utf8)
        for line in data.split(separator: UInt8(ascii: "\n")).reversed() {
            guard line.range(of: marker) != nil,
                  let event = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let payload = event["payload"] as? [String: Any],
                  let limits = payload["rate_limits"] as? [String: Any]
            else { continue }
            if let limitId = limits["limit_id"] as? String, limitId != "codex", limitId.contains("-") { continue }

            let bars = [("primary", "5-hour limit"), ("secondary", "Weekly limit")]
                .compactMap { key, fallback -> UsageBar? in
                    guard let window = limits[key] as? [String: Any] else { return nil }
                    let minutes = (window["window_minutes"] as? NSNumber)?.doubleValue
                    return bar(label: windowLabel(minutes: minutes, fallback: fallback),
                               usedPercent: window["used_percent"], resetAt: window["resets_at"])
                }
            guard !bars.isEmpty else { continue }

            let timestamp = (event["timestamp"] as? String).flatMap { ts -> Date? in
                let fmt = ISO8601DateFormatter()
                fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                return fmt.date(from: ts)
            }
            return CodexUsage(bars: bars,
                              plan: limits["plan_type"] as? String,
                              limitReached: bars.contains { $0.percentage >= 100 },
                              snapshotDate: timestamp)
        }
        return nil
    }

    // MARK: - Helpers

    /// "5-hour limit", "Weekly limit", "30-day limit"... from the window's length, since plans
    /// differ in which windows they have. Falls back to the slot's usual name.
    private nonisolated static func windowLabel(minutes: Double?, fallback: String) -> String {
        guard let minutes, minutes > 0 else { return fallback }
        let rounded = Int(minutes.rounded())
        if rounded == 7 * 24 * 60 { return "Weekly limit" }
        if rounded % (24 * 60) == 0 { return "\(rounded / (24 * 60))-day limit" }
        if rounded % 60 == 0 { return "\(rounded / 60)-hour limit" }
        return "\(rounded)-minute limit"
    }

    /// A window whose reset time has passed is shown as reset, so an old snapshot
    /// doesn't report a limit that no longer applies.
    private nonisolated static func bar(label: String, usedPercent: Any?, resetAt: Any?) -> UsageBar? {
        guard let used = (usedPercent as? NSNumber)?.doubleValue else { return nil }
        guard let epoch = (resetAt as? NSNumber)?.doubleValue else {
            return UsageBar(label: label, percentage: used, resetInfo: "")
        }
        let reset = Date(timeIntervalSince1970: epoch)
        if reset <= Date() {
            return UsageBar(label: label, percentage: 0, resetInfo: "Reset since last check")
        }
        return UsageBar(label: label, percentage: used, resetInfo: resetDescription(for: reset))
    }
}

// MARK: - Finding the Codex CLI

enum CodexCLI {
    static let pathOverrideKey = "codexCLIPath"

    /// Path chosen in Settings, if any.
    static var overridePath: String? {
        guard let path = UserDefaults.standard.string(forKey: pathOverrideKey), !path.isEmpty else { return nil }
        return path
    }

    /// Apps opened from the Dock don't get your shell's PATH, so look in the usual install
    /// places first, then ask your login shell.
    static func locate() async -> URL? {
        await Task.detached(priority: .utility) { () -> URL? in
            let fm = FileManager.default
            if let path = Self.candidates().first(where: { fm.isExecutableFile(atPath: $0) }) {
                return URL(fileURLWithPath: path)
            }
            if let path = Self.lookupInLoginShell(), fm.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
            return nil
        }.value
    }

    private static func candidates() -> [String] {
        let home = NSHomeDirectory()
        var paths = [
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            "\(home)/.local/bin/codex",
            "\(home)/.npm-global/bin/codex",
            "\(home)/.bun/bin/codex",
            "\(home)/.volta/bin/codex",
            "\(home)/Library/pnpm/codex",
            "\(home)/.cargo/bin/codex",
        ]
        let nvm = "\(home)/.nvm/versions/node"
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvm) {
            paths += versions
                .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
                .map { "\(nvm)/\($0)/bin/codex" }
        }
        // The Codex desktop app ships its own copy of the CLI
        paths.append("/Applications/Codex.app/Contents/Resources/codex")
        return paths
    }

    private static func lookupInLoginShell() -> String? {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = ["-l", "-c", "command -v codex"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: watchdog)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        return String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { $0.hasPrefix("/") }
    }

    /// npm installs `codex` as a Node script, so Node must be on PATH too.
    static func environment(for executable: URL) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let extra = [executable.deletingLastPathComponent().path,
                     "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        env["PATH"] = (extra + [env["PATH"] ?? ""]).filter { !$0.isEmpty }.joined(separator: ":")
        return env
    }
}

// MARK: - App-server connection

enum CodexRPCError: LocalizedError {
    case cliMissing
    case launchFailed(String)
    case closed
    case timedOut(String)
    case server(String)

    var errorDescription: String? {
        switch self {
        case .cliMissing: return "Codex CLI not found — install it or choose it in Settings"
        case .launchFailed(let reason): return "couldn't start Codex: \(reason)"
        case .closed: return "Codex stopped unexpectedly"
        case .timedOut(let method): return "Codex didn't answer \(method)"
        case .server(let message): return message
        }
    }
}

/// One `codex app-server` process spoken to over stdio: newline-delimited JSON-RPC 2.0,
/// without the "jsonrpc" field. Replies are matched to requests by id; notifications go to
/// the notification handler.
final class CodexRPCConnection: @unchecked Sendable {
    private struct Box: @unchecked Sendable { let value: Any }

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let lock = NSLock()
    private var buffer = Data()
    private var nextId = 1
    private var pending: [Int: CheckedContinuation<Box, Error>] = [:]
    private var isClosed = false
    private var notificationHandler: (@Sendable (String, [String: Any]) -> Void)?
    private var closedHandler: (@Sendable () -> Void)?

    /// A write to a pipe whose reader has exited would otherwise kill ClaudeBar with SIGPIPE.
    private static let ignoreSigpipe: Void = { _ = signal(SIGPIPE, SIG_IGN) }()

    private init(executable: URL) throws {
        _ = Self.ignoreSigpipe
        process.executableURL = executable
        process.arguments = ["app-server"]
        process.environment = CodexCLI.environment(for: executable)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] _ in self?.shutDown() }
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                self?.shutDown()
                return
            }
            self?.consume(chunk)
        }
        do {
            try process.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            throw CodexRPCError.launchFailed(error.localizedDescription)
        }
    }

    /// Starts the app server and does the initialize handshake.
    static func open(executable: URL) async throws -> CodexRPCConnection {
        let connection = try CodexRPCConnection(executable: executable)
        do {
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
            _ = try await connection.request("initialize", params: [
                "clientInfo": ["name": "claudebar", "title": "ClaudeBar", "version": version],
            ], timeout: 20)
            try connection.send(["method": "initialized", "params": [String: Any]()])
            return connection
        } catch {
            connection.close()
            throw error
        }
    }

    func setHandlers(notification: @escaping @Sendable (String, [String: Any]) -> Void,
                     closed: @escaping @Sendable () -> Void) {
        lock.lock()
        notificationHandler = notification
        closedHandler = closed
        lock.unlock()
    }

    func request(_ method: String, params: Any? = nil, timeout: TimeInterval = 20) async throws -> Any {
        lock.lock()
        let id = nextId
        nextId += 1
        lock.unlock()
        let message: [String: Any] = ["id": id, "method": method, "params": params ?? NSNull()]

        let box: Box = try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            guard !isClosed else {
                lock.unlock()
                continuation.resume(throwing: CodexRPCError.closed)
                return
            }
            pending[id] = continuation
            lock.unlock()
            do {
                try send(message)
            } catch {
                resolve(id, with: .failure(CodexRPCError.closed))
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.resolve(id, with: .failure(CodexRPCError.timedOut(method)))
            }
        }
        return box.value
    }

    /// Closing stdin tells the app server to exit; terminate in case it doesn't.
    func close() {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        shutDown()
    }

    private func send(_ message: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(0x0A)
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    private func consume(_ chunk: Data) {
        lock.lock()
        buffer.append(chunk)
        var lines: [Data] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            lines.append(buffer.subdata(in: buffer.startIndex..<newline))
            buffer.removeSubrange(buffer.startIndex...newline)
        }
        let handler = notificationHandler
        lock.unlock()

        for line in lines {
            guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if let id = (message["id"] as? NSNumber)?.intValue, message["method"] == nil {
                if let error = message["error"] as? [String: Any] {
                    resolve(id, with: .failure(CodexRPCError.server(error["message"] as? String ?? "Codex returned an error")))
                } else {
                    resolve(id, with: .success(Box(value: message["result"] ?? NSNull())))
                }
            } else if message["id"] == nil, let method = message["method"] as? String {
                handler?(method, message["params"] as? [String: Any] ?? [:])
            }
            // Requests from the server (approvals) only come with threads, which ClaudeBar never starts.
        }
    }

    private func resolve(_ id: Int, with result: Result<Box, Error>) {
        lock.lock()
        let continuation = pending.removeValue(forKey: id)
        lock.unlock()
        continuation?.resume(with: result)
    }

    private func shutDown() {
        lock.lock()
        let wasClosed = isClosed
        isClosed = true
        let waiting = pending
        pending.removeAll()
        let closed = closedHandler
        closedHandler = nil
        notificationHandler = nil
        lock.unlock()
        waiting.values.forEach { $0.resume(throwing: CodexRPCError.closed) }
        if !wasClosed { closed?() }
    }
}

/// Resolves once, with whichever comes first: the login result, a cancel, or the timeout.
private final class LoginSignal: @unchecked Sendable {
    enum Outcome {
        case success
        case failure(String)
    }

    private let lock = NSLock()
    private var outcome: Outcome?
    private var continuation: CheckedContinuation<Outcome, Never>?

    func finish(_ result: Outcome) {
        lock.lock()
        guard outcome == nil else { lock.unlock(); return }
        outcome = result
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(returning: result)
    }

    func wait(timeout: TimeInterval) async -> Outcome {
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.finish(.failure("Sign-in timed out"))
        }
        return await withCheckedContinuation { continuation in
            lock.lock()
            if let outcome {
                lock.unlock()
                continuation.resume(returning: outcome)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }
}
