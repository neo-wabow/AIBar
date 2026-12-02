import Darwin
import Foundation

struct AntigravityAccountReading: Codable, Equatable {
    let email: String
    let capturedAt: Date
    let limits: [ScopedLimit]
    var source: AntigravityQuotaSource?
    var cliProfile: AntigravityCLIProfile?

    var key: String { email.lowercased() }
    var quotaSource: AntigravityQuotaSource { source ?? .desktop }
    var storageKey: String { "\(quotaSource.rawValue):\(key)" }

    func displayLimits(at now: Date) -> [ScopedLimit] {
        let displayed = quotaSource == .desktop || limits.isEmpty ? limits : AntigravityCLIQuota.fourWindows(limits)
        return displayed.map { limit in
            var limit = limit
            let reset = limit.window.resetsAt
            let isStale = reset.map { $0 <= now } ?? (now.timeIntervalSince(capturedAt) > RateWindow.unknownResetMaxAge)
            if isStale {
                limit.window.usedPercent = nil
                limit.window.isExpired = true
            }
            return limit
        }
    }

    func usage(isLive: Bool, now: Date) -> ProviderUsage {
        var usage = ProviderUsage(kind: .antigravity, accountName: email)
        usage.isAntigravityLive = isLive
        usage.antigravitySource = quotaSource
        usage.rateLimitCapturedAt = capturedAt
        usage.scopedLimits = displayLimits(at: now)
        let time = DateFormatters.reset.string(from: capturedAt)
        switch quotaSource {
        case .cli:
            usage.note = limits.isEmpty ? "CLI 已回報帳號，尚未取得有效額度。"
                : "Antigravity CLI 額度最後同步於 \(time)。"
        case .cliImport:
            usage.note = "舊版 CLI 額度快照，記錄於 \(time)。請從帳號設定開啟 agy，以接收自動回報。"
        case .desktop:
            usage.note = isLive ? "Antigravity 桌面版額度，最後同步於 \(time)。"
                : "最後同步於 \(time)。請在 Antigravity 桌面版切換到這個帳號以更新額度。"
        }
        return usage
    }
}

struct AntigravityAccountCache {
    let fileManager: FileManager

    private var file: URL {
        fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(".ai-usage/antigravity", isDirectory: true)
            .appendingPathComponent("accounts.json")
    }

    private var removalsFile: URL {
        file.deletingLastPathComponent().appendingPathComponent("cli-removals.json")
    }

    private func savedReadings() -> [AntigravityAccountReading] {
        guard let data = try? Data(contentsOf: file),
              let accounts = try? JSONDecoder().decode([AntigravityAccountReading].self, from: data) else {
            return []
        }
        return accounts
    }

    private func removals() throws -> [String: Date] {
        do {
            return try JSONDecoder().decode([String: Date].self, from: Data(contentsOf: removalsFile))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return [:]
        }
    }

    private func keeping(_ readings: [AntigravityAccountReading], after removals: [String: Date]) -> [AntigravityAccountReading] {
        readings.filter { $0.quotaSource == .desktop || removals[$0.key] == nil }
    }

    func load() -> [AntigravityAccountReading] {
        guard let removed = try? removals() else { return savedReadings().filter { $0.quotaSource == .desktop } }
        return keeping(savedReadings(), after: removed)
    }

    func removeCLIAccount(_ email: String, now: Date = Date()) throws {
        try withLock {
            var removed = try removals()
            removed[email.lowercased()] = now
            // Save the removal before pruning the cache so callbacks from older
            // AIBar helpers cannot make a removed CLI account visible again.
            try JSONEncoder().encode(removed).write(to: removalsFile, options: .atomic)
            let previous = savedReadings()
            let remaining = keeping(previous, after: removed)
            if remaining != previous {
                try JSONEncoder().encode(remaining).write(to: file, options: .atomic)
            }
        }
    }

    func record(_ readings: [AntigravityAccountReading], unchangedInterval: TimeInterval = 0,
                enrollmentStartedAt: Date? = nil) throws -> [AntigravityAccountReading] {
        try withLock {
            let previousRemovals = try removals()
            let previous = savedReadings()
            var removed = previousRemovals
            let allowed = readings.filter { reading in
                if reading.quotaSource == .cli, enrollmentStartedAt == nil, let profile = reading.cliProfile,
                   !previous.contains(where: { $0.storageKey == reading.storageKey && $0.cliProfile == profile }) {
                    return false
                }
                guard reading.quotaSource != .desktop, let removal = previousRemovals[reading.key] else { return true }
                guard let enrollmentStartedAt, enrollmentStartedAt > removal else { return false }
                removed.removeValue(forKey: reading.key)
                return true
            }

            let accounts = Self.merging(allowed, into: keeping(previous, after: previousRemovals),
                                        unchangedInterval: unchangedInterval)
            if accounts != previous {
                try JSONEncoder().encode(accounts).write(to: file, options: .atomic)
            }
            if removed != previousRemovals {
                try JSONEncoder().encode(removed).write(to: removalsFile, options: .atomic)
            }
            return accounts
        }
    }

    private func withLock<T>(_ work: () throws -> T) throws -> T {
        let directory = file.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        let descriptor = open(directory.appendingPathComponent("accounts.lock").path, O_CREAT | O_WRONLY, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

        return try work()
    }

    static func merging(_ readings: [AntigravityAccountReading],
                        into previous: [AntigravityAccountReading],
                        unchangedInterval: TimeInterval = 0) -> [AntigravityAccountReading] {
        var accounts: [String: AntigravityAccountReading] = [:]
        for reading in previous + readings {
            if let saved = accounts[reading.storageKey] {
                if saved.cliProfile != nil, reading.cliProfile == nil { continue }
                if !saved.limits.isEmpty, reading.limits.isEmpty { continue }
                if reading.capturedAt < saved.capturedAt { continue }
                if saved.limits == reading.limits, reading.capturedAt.timeIntervalSince(saved.capturedAt) < unchangedInterval {
                    continue
                }
            }
            accounts[reading.storageKey] = reading
        }
        return accounts.values.sorted { $0.storageKey < $1.storageKey }
    }

    static func preferred(_ readings: [AntigravityAccountReading], live: Set<String>,
                          now: Date) -> [AntigravityAccountReading] {
        var accounts: [String: AntigravityAccountReading] = [:]
        func rank(_ reading: AntigravityAccountReading) -> Int {
            guard reading.usage(isLive: false, now: now).antigravityRemaining(at: now) != nil else { return 0 }
            return reading.quotaSource == .desktop && live.contains(reading.key) ? 2 : 1
        }
        for reading in readings {
            if let saved = accounts[reading.key] {
                let candidate = rank(reading)
                let existing = rank(saved)
                if candidate < existing || (candidate == existing && reading.capturedAt <= saved.capturedAt) {
                    continue
                }
            }
            accounts[reading.key] = reading
        }
        return accounts.values.sorted { $0.key < $1.key }
    }
}
