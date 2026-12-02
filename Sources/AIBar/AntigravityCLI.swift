import CoreFoundation
import Foundation

enum AntigravityCLI {
    private static let hookMarker = ": AIBarAntigravityStatusLine_v1 "

    private struct PreviousStatusLine: Codable {
        let command: String?
        let enabled: Bool
    }

    static func settingsURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        // The CLI can run with a separate HOME. The account cache itself still
        // belongs to the macOS user running AIBar.
        let home = environment["HOME"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
            ?? FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".gemini/antigravity-cli/settings.json")
    }

    static func installCollector(from executable: URL, fileManager: FileManager = .default) throws -> URL {
        let macOS = executable.deletingLastPathComponent()
        let contents = macOS.deletingLastPathComponent()
        let sourceBundle = contents.deletingLastPathComponent()
        guard macOS.lastPathComponent == "MacOS", contents.lastPathComponent == "Contents",
              sourceBundle.pathExtension == "app" else { return executable }

        let directory = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(".ai-usage/antigravity", isDirectory: true)
        let collector = directory.appendingPathComponent("AIBar CLI Collector.app", isDirectory: true)
        let installedBinary = collector.appendingPathComponent("Contents/MacOS").appendingPathComponent(executable.lastPathComponent)
        if fileManager.contentsEqual(atPath: executable.path, andPath: installedBinary.path),
           fileManager.contentsEqual(atPath: contents.appendingPathComponent("Info.plist").path,
                                     andPath: collector.appendingPathComponent("Contents/Info.plist").path) {
            return installedBinary
        }

        let staging = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        defer { try? fileManager.removeItem(at: staging) }
        let candidate = staging.appendingPathComponent(collector.lastPathComponent, isDirectory: true)
        // The Mach-O signature includes Info.plist and the bundle resources.
        try fileManager.copyItem(at: sourceBundle, to: candidate)
        if fileManager.fileExists(atPath: collector.path) {
            _ = try fileManager.replaceItemAt(collector, withItemAt: candidate)
        } else {
            try fileManager.moveItem(at: candidate, to: collector)
        }
        return installedBinary
    }

    @discardableResult
    static func installStatusLine(in settings: URL, executable: URL, fileManager: FileManager = .default) throws -> [String: Any] {
        let settings = settings.resolvingSymlinksInPath()
        let exists = fileManager.fileExists(atPath: settings.path)
        let original = exists ? try Data(contentsOf: settings) : nil
        var config: [String: Any] = [:]
        if let original {
            guard let existing = try JSONSerialization.jsonObject(with: original) as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            config = existing
        }

        var statusLine = config["statusLine"] as? [String: Any] ?? [:]
        let currentCommand = statusLine["command"] as? String
        let previous: PreviousStatusLine
        if let currentCommand, currentCommand.hasPrefix(hookMarker) {
            let encoded = currentCommand.dropFirst(hookMarker.count).prefix(while: { $0 != ";" })
            guard let data = Data(base64Encoded: String(encoded)) else { throw CocoaError(.fileReadCorruptFile) }
            previous = try JSONDecoder().decode(PreviousStatusLine.self, from: data)
        } else {
            previous = PreviousStatusLine(command: currentCommand, enabled: statusLine["enabled"] as? Bool ?? true)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let state = try encoder.encode(previous).base64EncodedString()
        let capture = "\(shellQuote(executable.path)) --capture-antigravity-statusline"
        var command = capture
        if let legacy = previous.command, previous.enabled, !legacy.isEmpty {
            command = """
            payload=$(/bin/cat); printf '%s\\n' "$payload" | \(capture); printf '%s\\n' "$payload" | /bin/sh -c \(shellQuote(legacy))
            """
        } else {
            statusLine["stack_with_default"] = true
        }
        statusLine["command"] = hookMarker + state + "; " + command
        statusLine["type"] = "command"
        statusLine["enabled"] = true
        config["statusLine"] = statusLine

        let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try fileManager.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        if data != original {
            let onDisk = fileManager.fileExists(atPath: settings.path) ? try Data(contentsOf: settings) : nil
            guard onDisk == original else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "設定檔已變更，請重試。"])
            }
            try data.write(to: settings, options: .atomic)
        }
        return statusLine
    }

    static func readPayload(from input: FileHandle) throws -> Data? {
        let limit = 1_048_576
        var payload = Data()
        while payload.count <= limit {
            guard let chunk = try input.read(upToCount: min(65_536, limit + 1 - payload.count)), !chunk.isEmpty else {
                return payload
            }
            payload.append(chunk)
        }
        return nil
    }

    @discardableResult
    static func capture(_ data: Data, now: Date = Date(), fileManager: FileManager = .default,
                        setupID: UUID? = nil) throws -> Bool {
        let setup = setupID.map { AntigravityCLISetup(id: $0, fileManager: fileManager) }
        guard let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              payload["product"] as? String == "antigravity" else {
            setup?.reportStatus(.captureFailed)
            return false
        }
        guard let email = AntigravityUsage.normalizedEmail(payload["email"]) else {
            setup?.reportStatus(.waitingForIdentity)
            return false
        }
        let reading = reading(from: payload, email: email, now: now)
        if let setup, setup.usesIsolatedHome {
            setup.report(reading)
            return true
        }
        do {
            let saved = try AntigravityAccountCache(fileManager: fileManager).record(
                [reading], unchangedInterval: 30, enrollmentStartedAt: setup?.enrollmentStartedAt
            )
            guard saved.contains(where: { $0.storageKey == reading.storageKey }) else { return false }
        } catch {
            setup?.reportStatus(.captureFailed)
            throw error
        }
        setup?.report(reading)
        return true
    }

    private static func reading(from payload: [String: Any], email: String, now: Date) -> AntigravityAccountReading {
        let quota = payload["quota"] as? [String: [String: Any]] ?? [:]
        var families: [String: [[String: Any]]] = [:]
        for (id, status) in quota {
            let family: String
            switch id {
            case "gemini-5h", "gemini-weekly": family = "Gemini"
            case "3p-5h", "3p-weekly": family = "Claude + GPT"
            default:
                let parts = id.split(separator: "-")
                let stem = ["5h", "weekly"].contains(parts.last.map(String.init) ?? "") ? parts.dropLast() : parts[...]
                family = stem.map { $0.capitalized }.joined(separator: " ")
            }
            var bucket: [String: Any] = ["bucketId": id]
            bucket["remainingFraction"] = status["remaining_fraction"]
            bucket["disabled"] = status["disabled"]
            if let reset = status["reset_time"] as? String, !reset.isEmpty {
                if !reset.hasPrefix("1970-01-01") { bucket["resetTime"] = reset }
            } else if let seconds = status["reset_in_seconds"] as? NSNumber,
                      CFGetTypeID(seconds) != CFBooleanGetTypeID(),
                      seconds.doubleValue > 0, seconds.doubleValue <= 8 * 24 * 60 * 60 {
                bucket["resetTime"] = now.addingTimeInterval(seconds.doubleValue)
            }
            families[family, default: []].append(bucket)
        }
        let familyOrder = ["Gemini", "Claude + GPT"]
        let order = familyOrder + families.keys.filter { !familyOrder.contains($0) }.sorted()
        let groups: [[String: Any]] = order.compactMap { family in
            guard let buckets = families[family] else { return nil }
            return ["displayName": family, "buckets": buckets.sorted {
                ($0["bucketId"] as? String ?? "") < ($1["bucketId"] as? String ?? "")
            }]
        }
        let limits = AntigravityUsage.parseGroups(groups, now: now)
        return AntigravityAccountReading(email: email, capturedAt: now, limits: limits, source: .cli)
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
