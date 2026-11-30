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

    func collect() -> ProviderUsage {
        var usage = ProviderUsage(kind: .antigravity)
        let directory = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/daemon", isDirectory: true)
        let files = (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let hubs = files.filter { $0.lastPathComponent.hasPrefix("hub_") && $0.pathExtension == "json" }
        usage.note = "請開啟 Antigravity 桌面版並登入，AIBar 會自動同步額度。"

        for file in hubs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let attributes = try? fileManager.attributesOfItem(atPath: file.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                  let size = attributes[.size] as? NSNumber, size.intValue <= 4096,
                  let data = try? Data(contentsOf: file),
                  let hub = try? JSONDecoder().decode(Hub.self, from: data),
                  hub.httpPort > 0, !hub.csrfToken.isEmpty, Self.isAntigravityServer(hub.pid) else {
                continue
            }

            usage.note = "暫時無法從 Antigravity 桌面版取得額度，稍後會自動重試。"
            let url = URL(string: "http://127.0.0.1:\(hub.httpPort)/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary")!
            var request = URLRequest(url: url, timeoutInterval: 4)
            request.httpMethod = "POST"
            request.httpBody = Data("{}".utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
            request.setValue(hub.csrfToken, forHTTPHeaderField: "X-Codeium-Csrf-Token")
            guard let (response, status) = try? send(request), status == 200 else { continue }

            let now = Date()
            let limits = Self.parse(response, now: now)
            guard !limits.isEmpty else { continue }
            usage.scopedLimits = limits
            usage.rateLimitCapturedAt = now
            usage.note = "Antigravity 桌面版額度，最後同步於 \(DateFormatters.reset.string(from: now))。"
            break
        }
        return usage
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
                let reset = ((bucket["resetTime"] ?? remaining?["resetTime"]) as? String).flatMap {
                    resetFormatter.date(from: $0) ?? fractionalResetFormatter.date(from: $0)
                }
                let window = RateWindow(usedPercent: (1 - fraction.doubleValue) * 100, windowMinutes: minutes,
                                        resetsAt: reset, isExpired: reset.map { $0 <= now } ?? false)
                return ScopedLimit(label: "\(family) · \(label)", window: window)
            }.sorted { ($0.window.windowMinutes ?? Int.max) < ($1.window.windowMinutes ?? Int.max) }
        }
    }
}
