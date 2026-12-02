import CoreFoundation
import Darwin
import Foundation

struct AntigravityUsage {
    private struct Hub: Decodable {
        let pid: Int32
        let httpPort: UInt16
        let csrfToken: String
    }

    let fileManager: FileManager
    var send: (URLRequest) throws -> (Data, Int) = { try QuotaHTTP.send($0, loopback: true) }
    var isServer: (Int32) -> Bool = Self.isAntigravityServer
    var readCLIQuota: (() throws -> AntigravityCLIQuota)?
    var readCLIProfileQuota: ((AntigravityCLIProfile) throws -> AntigravityCLIQuota)?

    func collect(persist: Bool = true) -> [ProviderUsage] {
        let cache = AntigravityAccountCache(fileManager: fileManager)
        var observations: [AntigravityAccountReading] = []
        var signedIn = Set<String>()
        var live = Set<String>()
        var connected = false
        var anonymous: ProviderUsage?
        let directory = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/daemon", isDirectory: true)
        let files = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let hubs = files.filter { $0.lastPathComponent.hasPrefix("hub_") && $0.pathExtension == "json" }

        for file in hubs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let attributes = try? fileManager.attributesOfItem(atPath: file.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                  let size = attributes[.size] as? NSNumber, size.intValue <= 4096,
                  let data = try? Data(contentsOf: file),
                  let hub = try? JSONDecoder().decode(Hub.self, from: data),
                  hub.httpPort > 0, !hub.csrfToken.isEmpty, isServer(hub.pid) else {
                continue
            }
            connected = true
            let before = request("GetUserStatus", from: hub, timeout: 2).flatMap(Self.email)
            let response = request("RetrieveUserQuotaSummary", from: hub, timeout: 4)
            let after = request("GetUserStatus", from: hub, timeout: 2).flatMap(Self.email)
            // Quota responses do not identify the account. A switch mid-refresh
            // must never put the new account's quota on the old account's card.
            guard before?.lowercased() == after?.lowercased() else { continue }

            let capturedAt = Date()
            let limits = response.map { Self.parse($0, now: capturedAt) } ?? []
            if let email = after {
                let reading = AntigravityAccountReading(email: email, capturedAt: capturedAt, limits: limits)
                signedIn.insert(reading.key)
                observations.append(reading)
                if !limits.isEmpty { live.insert(reading.key) }
            } else if anonymous == nil, !limits.isEmpty {
                var usage = ProviderUsage(kind: .antigravity)
                usage.isAntigravityLive = true
                usage.scopedLimits = limits
                usage.rateLimitCapturedAt = capturedAt
                usage.note = "Antigravity 桌面版額度，最後同步於 \(DateFormatters.reset.string(from: capturedAt))。"
                anonymous = usage
            }
        }

        let cached = cache.load()
        let linked = cached.filter { $0.quotaSource == .cli && $0.cliProfile != nil }
        let cliQuota = persist && linked.isEmpty ? try? readCLIQuota?() : nil
        var cliUpdates: [String: AntigravityAccountReading] = [:]
        var cliErrors: [String: String] = [:]
        if let identifiedCLI = cliQuota?.reading() { cliUpdates[identifiedCLI.key] = identifiedCLI }
        if persist, let readCLIProfileQuota {
            for account in linked {
                guard let profile = account.cliProfile else { continue }
                do {
                    let quota = try readCLIProfileQuota(profile)
                    if let email = quota.email, email.lowercased() != account.key {
                        throw AntigravityCLIQuota.Failure.accountMismatch
                    }
                    cliUpdates[account.key] = quota.reading(for: account.email, profile: profile)
                } catch {
                    cliErrors[account.key] = error.localizedDescription
                }
            }
        }
        var readings = AntigravityAccountCache.merging(observations, into: cached)
        var saveFailed = false
        observations.append(contentsOf: cliUpdates.values)
        if persist, !observations.isEmpty {
            do { readings = try cache.record(observations) }
            catch { saveFailed = true }
        }
        let now = Date()
        let desktopReadings = Dictionary(uniqueKeysWithValues: readings.filter { $0.quotaSource == .desktop }
            .map { ($0.key, $0) })
        var cliReadings = Dictionary(uniqueKeysWithValues: AntigravityAccountCache.preferred(
            readings.filter { $0.quotaSource != .desktop }, live: [], now: now
        ).map { ($0.key, $0) })
        for reading in readings where reading.cliProfile != nil { cliReadings[reading.key] = reading }
        readings = AntigravityAccountCache.preferred(readings, live: live, now: now)
        var accounts = (readings.filter { signedIn.contains($0.key) } + readings.filter { !signedIn.contains($0.key) })
            .map { preferred in
                let cliReading = cliReadings[preferred.key]
                let reading = cliReading.flatMap { $0.cliProfile != nil ? $0 : nil } ?? preferred
                let isDesktopLive = reading.quotaSource == .desktop && live.contains(reading.key)
                let isCLILive = cliReading != nil && cliReading == cliUpdates[reading.key]
                let isLive = isDesktopLive || (reading.quotaSource == .cli && isCLILive)
                var usage = reading.usage(isLive: isLive, now: now)
                usage.antigravityDesktopReading = desktopReadings[reading.key]
                usage.antigravityCLIReading = cliReading
                usage.isAntigravityCLILive = isCLILive
                usage.antigravityCLISyncError = cliErrors[reading.key]
                if reading.quotaSource == .desktop, reading.limits.isEmpty {
                    usage.note = signedIn.contains(reading.key) ? "已登入，尚未取得有效額度，稍後會自動重試。"
                        : "尚未取得有效額度。請在 Antigravity 桌面版切換到這個帳號以同步。"
                } else if reading.quotaSource == .desktop, signedIn.contains(reading.key), !isLive {
                    usage.note = "暫時無法更新額度，最後同步於 \(DateFormatters.reset.string(from: reading.capturedAt))。"
                }
                if reading.quotaSource == .cli, let error = usage.antigravityCLISyncError {
                    usage.note = [usage.note, error].compactMap { $0 }.joined(separator: " ")
                }
                if saveFailed { usage.note = (usage.note ?? "") + " 無法將本次額度儲存到本機。" }
                return usage
            }
        if accounts.isEmpty, let anonymous { accounts.append(anonymous) }
        if let cliQuota, cliQuota.email == nil {
            var usage = ProviderUsage(kind: .antigravity)
            usage.antigravitySource = .cli
            usage.isAntigravityLive = true
            usage.isAntigravityCLILive = true
            usage.rateLimitCapturedAt = cliQuota.capturedAt
            usage.scopedLimits = cliQuota.limits
            usage.note = "CLI 額度最後同步於 \(DateFormatters.reset.string(from: cliQuota.capturedAt))。這次查詢未回傳 Email。"
            accounts.insert(usage, at: 0)
        }
        if !accounts.isEmpty { return accounts }
        var usage = ProviderUsage(kind: .antigravity)
        usage.note = connected ? "暫時無法從 Antigravity 桌面版取得額度，稍後會自動重試。"
            : "請登入 Antigravity 桌面版，或從終端機設定 agy 額度回報。"
        return [usage]
    }

    private func request(_ method: String, from hub: Hub, timeout: TimeInterval) -> Data? {
        let url = URL(string: "http://127.0.0.1:\(hub.httpPort)/exa.language_server_pb.LanguageServerService/\(method)")!
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue(hub.csrfToken, forHTTPHeaderField: "X-Codeium-Csrf-Token")
        guard let (response, status) = try? send(request), status == 200 else { return nil }
        return response
    }

    private static func email(_ data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let status = root["userStatus"] as? [String: Any] else { return nil }
        return normalizedEmail(status["email"])
    }

    static func normalizedEmail(_ value: Any?) -> String? {
        guard let email = value as? String,
              email.count <= 254, !email.contains(where: \.isWhitespace) else { return nil }
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { !$0.isEmpty } ? email : nil
    }

    private static func isAntigravityServer(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
        return String(cString: path).hasSuffix("/Antigravity.app/Contents/Resources/bin/language_server")
    }

    static func parse(_ data: Data, now: Date) -> [ScopedLimit] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let groups = (root["response"] as? [String: Any] ?? root)["groups"] as? [[String: Any]] else {
            return []
        }
        return parseGroups(groups, now: now)
    }

    static func parseGroups(_ groups: [[String: Any]], now: Date) -> [ScopedLimit] {
        let resetFormatter = ISO8601DateFormatter()
        let fractionalResetFormatter = ISO8601DateFormatter()
        fractionalResetFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return groups.flatMap { group -> [ScopedLimit] in
            let buckets = group["buckets"] as? [[String: Any]] ?? []
            return buckets.compactMap { bucket -> ScopedLimit? in
                let remaining = bucket["remaining"] as? [String: Any]
                guard bucket["disabled"] as? Bool != true, remaining?["disabled"] as? Bool != true,
                      let fraction = (bucket["remainingFraction"] ?? remaining?["remainingFraction"]) as? NSNumber,
                      CFGetTypeID(fraction) != CFBooleanGetTypeID(), (0...1).contains(fraction.doubleValue) else {
                    return nil
                }
                let id = bucket["bucketId"] as? String ?? ""
                let family: String
                switch id {
                case "gemini-5h", "gemini-weekly": family = "Gemini"
                case "3p-5h", "3p-weekly": family = "Claude + GPT"
                default: family = group["displayName"] as? String ?? "Antigravity"
                }
                let cadence = bucket["window"] as? String ?? id.split(separator: "-").last.map(String.init)
                let label: String
                let minutes: Int?
                switch cadence {
                case "5h":
                    label = "5 小時"
                    minutes = 5 * 60
                case "weekly":
                    label = "一週"
                    minutes = 7 * 24 * 60
                default:
                    label = bucket["displayName"] as? String ?? (id.isEmpty ? "額度" : id)
                    minutes = nil
                }
                let resetValue = bucket["resetTime"] ?? remaining?["resetTime"]
                let reset = (resetValue as? Date) ?? (resetValue as? String).flatMap {
                    resetFormatter.date(from: $0) ?? fractionalResetFormatter.date(from: $0)
                }
                let window = RateWindow(usedPercent: (1 - fraction.doubleValue) * 100, windowMinutes: minutes,
                                        resetsAt: reset, isExpired: reset.map { $0 <= now } ?? false)
                return ScopedLimit(label: "\(family) · \(label)", window: window)
            }.sorted { ($0.window.windowMinutes ?? Int.max) < ($1.window.windowMinutes ?? Int.max) }
        }
    }
}
