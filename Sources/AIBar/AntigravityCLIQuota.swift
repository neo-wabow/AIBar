import Darwin
import Foundation

struct AntigravityCLIProfile: Codable, Equatable, Sendable {
    let id: UUID
    let executable: URL

    static func home(for id: UUID, fileManager: FileManager) -> URL {
        fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(".ai-usage/antigravity/cli-profiles", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }

    func hasLogin(fileManager: FileManager) -> Bool {
        let token = Self.home(for: id, fileManager: fileManager)
            .appendingPathComponent(".gemini/antigravity-cli/antigravity-oauth-token")
        guard let attributes = try? fileManager.attributesOfItem(atPath: token.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else { return false }
        guard let permissions = attributes[.posixPermissions] as? NSNumber else { return false }
        return (permissions.intValue & 0o077) == 0
    }
}

struct AntigravityCLIQuota: Sendable {
    private static let queryLock = NSLock()
    let email: String?
    let limits: [ScopedLimit]
    let capturedAt: Date

    enum Failure: LocalizedError, Equatable {
        case missingCLI, activeCLI, queryInProgress, timedOut, signInRequired, commandFailed, invalidReport, invalidEmail
        case isolationUnavailable, accountMismatch

        var errorDescription: String? {
            switch self {
            case .missingCLI: return "找不到 agy。請使用「登入 CLI」完成安裝。"
            case .activeCLI: return "agy 工作階段仍在執行。關閉該工作階段後再讀取額度。"
            case .queryInProgress: return "AIBar 正在讀取 CLI 額度，請稍後再試。"
            case .timedOut: return "CLI 額度查詢逾時，請稍後再試。"
            case .signInRequired: return "agy 尚未登入。請先按「登入 CLI」。"
            case .commandFailed: return "agy 無法讀取額度。請確認目前帳號可在 agy 執行 /usage。"
            case .invalidReport: return "agy 沒有回傳可用的額度。"
            case .invalidEmail: return "請確認 agy 登入的 Google 帳號 Email。"
            case .isolationUnavailable: return "這個 agy 版本無法驗證獨立登入儲存。請更新 Antigravity CLI 後重試。"
            case .accountMismatch: return "CLI 回報的 Email 與要連結的帳號不同。請登入正確的帳號後重試。"
            }
        }
    }

    func reading(for confirmedEmail: String? = nil, profile: AntigravityCLIProfile? = nil) -> AntigravityAccountReading? {
        let typed = confirmedEmail?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let account = email ?? AntigravityUsage.normalizedEmail(typed) else { return nil }
        return AntigravityAccountReading(email: account, capturedAt: capturedAt, limits: limits, source: .cli, cliProfile: profile)
    }

    func record(for confirmedEmail: String? = nil, profile: AntigravityCLIProfile? = nil,
                fileManager: FileManager = .default) throws -> AntigravityAccountReading {
        if let profile, !profile.hasLogin(fileManager: fileManager) { throw Failure.signInRequired }
        guard let reading = reading(for: confirmedEmail, profile: profile) else { throw Failure.invalidEmail }
        _ = try AntigravityAccountCache(fileManager: fileManager).record([reading], enrollmentStartedAt: Date())
        return reading
    }

    static func verifyIsolation(_ profile: AntigravityCLIProfile, fileManager: FileManager = .default) throws {
        do { _ = try readIsolated(profile, fileManager: fileManager) }
        catch Failure.signInRequired { return }
    }

    static func read(profile: AntigravityCLIProfile, fileManager: FileManager = .default) throws -> Self {
        guard profile.hasLogin(fileManager: fileManager) else { throw Failure.signInRequired }
        return try readIsolated(profile, fileManager: fileManager)
    }

    private static func readIsolated(_ profile: AntigravityCLIProfile, fileManager: FileManager) throws -> Self {
        let home = AntigravityCLIProfile.home(for: profile.id, fileManager: fileManager)
        let executable = fileManager.isExecutableFile(atPath: profile.executable.path) ? profile.executable : nil
        return try read(executable: executable, home: home, timeout: 10, fileManager: fileManager,
                        isBusy: { false }, isolated: true)
    }

    static func read(executable: URL? = nil, home: URL? = nil, timeout: TimeInterval = 18,
                     fileManager: FileManager = .default, isBusy: () -> Bool = hasActiveSession,
                     isolated: Bool = false) throws -> Self {
        let home = home ?? fileManager.homeDirectoryForCurrentUser
        let searchHome = isolated ? fileManager.homeDirectoryForCurrentUser : home
        guard let agy = executable ?? findExecutable(home: searchHome, fileManager: fileManager) else {
            throw Failure.missingCLI
        }
        if !isolated, !queryLock.try() { throw Failure.queryInProgress }
        defer { if !isolated { queryLock.unlock() } }
        guard !isBusy() else { throw Failure.activeCLI }

        let directory = fileManager.temporaryDirectory.appendingPathComponent("AIBar-Quota-\(UUID().uuidString)")
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        defer { try? fileManager.removeItem(at: directory) }
        let stdout = directory.appendingPathComponent("stdout")
        let stderr = directory.appendingPathComponent("stderr")
        try Data().write(to: stdout)
        try Data().write(to: stderr)
        let output = try FileHandle(forWritingTo: stdout)
        let errors = try FileHandle(forWritingTo: stderr)
        defer { try? output.close(); try? errors.close() }

        let command = Process()
        command.executableURL = agy
        let log = directory.appendingPathComponent("agy.log")
        command.arguments = (isolated ? ["--log-file", log.path] : []) + ["usage", "--json"]
        command.currentDirectoryURL = directory
        var environment = isolated ? [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR": directory.path,
            "AGY_CLI_FORCE_FILE_TOKEN_STORAGE": "1"
        ] : ProcessInfo.processInfo.environment
        environment["HOME"] = home.path
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        command.environment = environment
        command.standardInput = FileHandle.nullDevice
        command.standardOutput = output
        command.standardError = errors
        let completed = DispatchSemaphore(value: 0)
        command.terminationHandler = { _ in completed.signal() }
        try command.run()
        guard completed.wait(timeout: .now() + timeout) == .success else {
            if command.isRunning { kill(command.processIdentifier, SIGKILL) }
            throw Failure.timedOut
        }
        if isolated {
            let marker = Data("Using file-based token storage because AGY_CLI_FORCE_FILE_TOKEN_STORAGE is set".utf8)
            guard let handle = try? FileHandle(forReadingFrom: log) else { throw Failure.isolationUnavailable }
            defer { try? handle.close() }
            guard let data = try handle.read(upToCount: 262_144), data.range(of: marker) != nil else {
                throw Failure.isolationUnavailable
            }
        }
        if command.terminationStatus != 0 {
            let handle = try FileHandle(forReadingFrom: stderr)
            defer { try? handle.close() }
            let message = String(decoding: try handle.read(upToCount: 4096) ?? Data(), as: UTF8.self).lowercased()
            if ["sign in", "log in", "not authenticated", "login"].contains(where: { message.contains($0) }) {
                throw Failure.signInRequired
            }
            throw Failure.commandFailed
        }
        let handle = try FileHandle(forReadingFrom: stdout)
        defer { try? handle.close() }
        guard let data = try AntigravityCLI.readPayload(from: handle) else { throw Failure.invalidReport }
        return try parse(data)
    }

    static func parse(_ data: Data, now: Date = Date()) throws -> Self {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure.invalidReport
        }
        let body: [String: Any]
        if let command = root["command"] as? [String: Any] {
            guard root["status"] as? String == "SUCCESS", (root["num_turns"] as? Int ?? 0) == 0,
                  command["name"] as? String == "usage",
                  let report = command["data"] as? [String: Any] else { throw Failure.invalidReport }
            body = report
        } else {
            body = root["data"] as? [String: Any] ?? root
        }
        guard let groups = body["groups"] as? [[String: Any]] else { throw Failure.invalidReport }
        let normalized = groups.map { group -> [String: Any] in
            let buckets = (group["buckets"] as? [[String: Any]] ?? []).compactMap { bucket -> [String: Any]? in
                var bucket = bucket
                bucket["bucketId"] = bucket["bucketId"] ?? bucket["id"]
                bucket["displayName"] = bucket["displayName"] ?? bucket["name"]
                bucket["remainingFraction"] = bucket["remainingFraction"] ?? bucket["remaining_fraction"]
                bucket["resetTime"] = bucket["resetTime"] ?? bucket["reset_time"]
                if let reset = bucket["resetTime"] as? String, reset.hasPrefix("1970-01-01") {
                    bucket.removeValue(forKey: "resetTime")
                }
                return bucket
            }
            return ["displayName": group["displayName"] ?? group["name"] ?? "Antigravity", "buckets": buckets]
        }
        let limits = AntigravityUsage.parseGroups(normalized, now: now)
        guard limits.contains(where: { !$0.window.isExpired && $0.window.remainingPercent != nil }) else {
            throw Failure.invalidReport
        }
        let account = (body["account"] as? [String: Any])?["email"] ?? body["account"]
        let email = [body["email"], account, root["email"]].compactMap(AntigravityUsage.normalizedEmail).first
        return Self(email: email, limits: fourWindows(limits), capturedAt: now)
    }

    static func fourWindows(_ limits: [ScopedLimit]) -> [ScopedLimit] {
        let expected = ["Gemini · 5 小時", "Gemini · 一週", "Claude + GPT · 5 小時", "Claude + GPT · 一週"]
        let standard = expected.map { label in
            limits.first { $0.label == label } ?? ScopedLimit(label: label, window: RateWindow())
        }
        return standard + limits.filter { !expected.contains($0.label) }
    }

    private static func findExecutable(home: URL, fileManager: FileManager) -> URL? {
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let directories = paths + [home.appendingPathComponent(".local/bin").path,
                                   home.appendingPathComponent(".antigravity/bin").path, "/opt/homebrew/bin", "/usr/local/bin"]
        return directories.filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0).appendingPathComponent("agy") }
            .first { fileManager.isExecutableFile(atPath: $0.path) }
    }

    private static func hasActiveSession() -> Bool {
        // Concurrent agy startup can resume another session on affected CLI builds.
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        command.arguments = ["-u", String(getuid()), "-x", "agy|antigravity"]
        command.standardOutput = FileHandle.nullDevice
        command.standardError = FileHandle.nullDevice
        do { try command.run() }
        catch { return false }
        command.waitUntilExit()
        return command.terminationStatus == 0
    }
}
