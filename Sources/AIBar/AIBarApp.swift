import Foundation
import SwiftUI

@main
enum AIBarMain {
    @MainActor
    static func main() {
        if CommandLine.arguments.dropFirst().first == "--add-antigravity-account" {
            do {
                let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
                let collector = try AntigravityCLI.installCollector(from: executable)
                let setup = ProcessInfo.processInfo.environment[AntigravityCLISetup.environmentKey]
                    .flatMap(UUID.init(uuidString:)).map { AntigravityCLISetup(id: $0) }
                let settings: URL
                if let setup {
                    guard let profile = setup.isolatedProfile() else { throw AntigravityCLIQuota.Failure.isolationUnavailable }
                    try AntigravityCLIQuota.verifyIsolation(profile)
                    settings = setup.isolatedStatusLineSettings
                } else {
                    settings = AntigravityCLI.settingsURL()
                }
                let statusLine = try AntigravityCLI.installStatusLine(in: settings, executable: collector)
                try setup?.writeSettingsOverride(statusLine: statusLine)
                print(setup == nil
                    ? "已設定 Antigravity CLI 額度回報。請重新開啟 agy、登入要加入的帳號，再執行 /usage。"
                    : "已準備獨立的 Antigravity CLI 登入環境。")
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("無法設定 Antigravity CLI 額度回報。\(error.localizedDescription)\n".utf8))
                exit(1)
            }
        }
        if CommandLine.arguments.dropFirst().first == "--capture-antigravity-statusline" {
            do {
                if let payload = try AntigravityCLI.readPayload(from: .standardInput) {
                    let setupID = ProcessInfo.processInfo.environment[AntigravityCLISetup.environmentKey]
                        .flatMap { UUID(uuidString: $0) }
                    let captured = try AntigravityCLI.capture(payload, setupID: setupID)
                    if setupID != nil {
                        print(captured ? "AIBar 已收到 CLI 帳號" : "AIBar 等待有效的 CLI 帳號回報")
                    }
                }
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("AIBar 無法儲存 Antigravity CLI 額度。\n".utf8))
                exit(1)
            }
        }

        if CommandLine.arguments.contains("--dump") {
            let snapshot = UsageCollector().collect()
            print(SnapshotText.render(snapshot))
            exit(snapshot.errors.isEmpty ? 0 : 1)
        }

        if CommandLine.arguments.contains("--discover-claude") {
            let accounts = ClaudeAccountDiscovery().discover()
            if accounts.isEmpty {
                print("No logged-in Claude accounts found")
            }
            for account in accounts {
                let dir = account.configDir ?? "(default ~/.claude)"
                let email = account.email ?? "?"
                let sub = account.subscriptionType ?? "?"
                print("• \(account.suggestedLabel)  dir=\(dir)  email=\(email)  sub=\(sub)  service=\(account.keychainService)")
            }
            exit(0)
        }
        AIBarApp.main()
    }
}

struct AIBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}
