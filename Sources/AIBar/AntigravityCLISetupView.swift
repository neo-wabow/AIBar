import AppKit
import SwiftUI

enum AntigravityCLISetupPhase {
    case ready, openingTerminal, checkingCLI, readingQuota
    case receipt(AntigravityCLISetupReceipt)
    case confirmingAccount(AntigravityCLIQuota)

    var isBusy: Bool {
        switch self {
        case .openingTerminal, .readingQuota: return true
        default: return false
        }
    }

    var receipt: AntigravityCLISetupReceipt? {
        if case let .receipt(receipt) = self { return receipt }
        return nil
    }

    var pendingQuota: AntigravityCLIQuota? {
        if case let .confirmingAccount(quota) = self { return quota }
        return nil
    }

    static func afterReading(_ quota: AntigravityCLIQuota, confirmedEmail: String? = nil,
                             profile: AntigravityCLIProfile? = nil,
                             fileManager: FileManager = .default) throws -> Self {
        guard quota.email != nil || confirmedEmail != nil else { return .confirmingAccount(quota) }
        let saved = try quota.record(for: confirmedEmail, profile: profile, fileManager: fileManager)
        return .receipt(AntigravityCLISetupReceipt(result: .reported, email: saved.email, hasQuota: true))
    }
}

struct AntigravityCLISetupView: View {
    let expectedEmail: String?
    let onRefresh: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var setup: AntigravityCLISetup?
    @State private var phase = AntigravityCLISetupPhase.ready
    @State private var openError: String?
    @State private var confirmedEmail = ""
    @State private var reportedCLIEmail: String?
    @State private var pendingProfile: AntigravityCLIProfile?
    private var receipt: AntigravityCLISetupReceipt? { phase.receipt }
    private var reported: Bool { receipt?.result == .reported && receipt?.hasQuota == true }
    private var needsInstallation: Bool {
        receipt?.result == .missingCLI || receipt?.result == .installationFailed
    }
    private var launchTitle: String {
        if needsInstallation { return "安裝 CLI 並繼續" }
        return setup == nil ? "登入 CLI…" : "重新登入 CLI…"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("加入 Antigravity CLI 帳號")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(AppColors.ink)

            VStack(alignment: .leading, spacing: 7) {
                Text("每個帳號需登入一次。登入後在 agy 執行 /usage，再用 /exit 回到 AIBar。")
                if let expectedEmail {
                    Text("要連結的帳號 \(expectedEmail)")
                        .foregroundStyle(AppColors.secondary)
                }
            }
            .font(.system(size: 13))
            .fixedSize(horizontal: false, vertical: true)

            status

            HStack {
                Link("CLI 安裝說明", destination: URL(string: "https://antigravity.google/docs/getting-started")!)
                Spacer()
                if reported {
                    Button("完成") { dismiss() }
                        .buttonStyle(.borderedProminent)
                        .tint(AppColors.antigravityAccent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("關閉") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(phase.isBusy)
                    if phase.pendingQuota == nil { launchButton }
                }
            }
        }
        .padding(22)
        .frame(width: 425)
        .interactiveDismissDisabled(phase.isBusy)
        .task(id: setup?.id) { await waitForReport() }
        .onDisappear {
            if setup != nil { onRefresh() }
            setup?.discard()
        }
    }

    private var launchButton: some View {
        Button(launchTitle) {
            let installIfMissing = needsInstallation
            Task { await start(installIfMissing: installIfMissing) }
        }
        .buttonStyle(.borderedProminent)
        .tint(AppColors.antigravityAccent)
        .disabled(phase.isBusy || receipt?.result == .installing)
    }

    @ViewBuilder
    private var status: some View {
        if let openError {
            Label(openError, systemImage: "exclamationmark.circle")
                .foregroundStyle(.red)
        }
        switch phase {
        case .ready:
            EmptyView()
        case .openingTerminal:
            progress("正在開啟終端機…")
        case .checkingCLI:
            if openError == nil { progress("正在確認 agy…") }
        case .readingQuota:
            progress("正在讀取 agy 額度…")
        case .confirmingAccount(let quota):
            quotaConfirmation(quota)
        case .receipt(let receipt):
            if openError == nil { receiptStatus(receipt) }
        }
    }

    @ViewBuilder
    private func receiptStatus(_ receipt: AntigravityCLISetupReceipt) -> some View {
        switch receipt.result {
        case .reported:
            VStack(alignment: .leading, spacing: 4) {
                Label(receipt.hasQuota == true ? "已連結自動更新" : "已收到帳號。請結束 agy 以完成連結。",
                      systemImage: "checkmark.circle.fill")
                    .foregroundStyle(AppColors.antigravityAccent)
                if let email = receipt.email {
                    Text(verbatim: email)
                        .textSelection(.enabled)
                }
            }
        case .missingCLI:
            Label("找不到 agy。按「安裝 CLI 並繼續」即可使用 Google 官方安裝程式。", systemImage: "exclamationmark.circle")
                .foregroundStyle(AppColors.secondary)
        case .installing:
            progress("正在安裝 Google Antigravity CLI…")
        case .installationFailed:
            Label("安裝 CLI 失敗。請查看終端機顯示的原因，或再試一次。", systemImage: "exclamationmark.circle")
                .foregroundStyle(.red)
        case .configurationFailed:
            Label("無法設定額度回報。請查看終端機顯示的原因。", systemImage: "exclamationmark.circle")
                .foregroundStyle(.red)
        case .waitingForReport:
            progress("等待 CLI 登入並結束 agy…")
        case .waitingForIdentity:
            progress("已收到 agy 狀態，等待已登入的 Google 帳號…")
        case .captureFailed:
            Label("agy 已啟動回報，但 AIBar 無法讀取或儲存。", systemImage: "exclamationmark.circle")
                .foregroundStyle(.red)
        case .sessionEnded:
            Label("agy 已關閉。", systemImage: "info.circle")
                .foregroundStyle(AppColors.secondary)
        }
    }

    private func quotaConfirmation(_ quota: AntigravityCLIQuota) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let reportedCLIEmail {
                Text("CLI 工作階段回報 \(reportedCLIEmail)。請確認這是查詢額度時登入的帳號。")
            } else {
                Text("已取得額度。請確認剛才在這個 CLI 視窗登入的 Email。")
            }
            ForEach(Array(quota.limits.enumerated()), id: \.offset) { _, limit in
                HStack {
                    Text(limit.label)
                    Spacer()
                    Text(limit.window.isExpired ? "待更新" : TokenFormat.percent(limit.window.remainingPercent))
                }
            }
            TextField("agy 登入的 Email", text: $confirmedEmail)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
            Button("確認並啟用自動更新") {
                do { try applyQuota(quota, confirmedEmail: confirmedEmail) }
                catch { openError = error.localizedDescription }
            }
                .buttonStyle(.borderedProminent)
                .tint(AppColors.antigravityAccent)
                .disabled(confirmedEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .font(.system(size: 12))
    }

    @MainActor
    private func readQuota(profile: AntigravityCLIProfile, reportedEmail: String?) async {
        guard !phase.isBusy, phase.pendingQuota == nil else { return }
        let previous = phase
        phase = .readingQuota
        openError = nil
        defer { if case .readingQuota = phase { phase = previous } }
        do {
            let quota = try await Task.detached(priority: .userInitiated) {
                try AntigravityCLIQuota.read(profile: profile)
            }.value
            pendingProfile = profile
            if quota.email == nil {
                reportedCLIEmail = reportedEmail
                confirmedEmail = reportedEmail ?? expectedEmail ?? ""
            }
            try applyQuota(quota)
        } catch AntigravityCLIQuota.Failure.missingCLI {
            phase = .receipt(AntigravityCLISetupReceipt(result: .missingCLI))
        } catch {
            openError = error.localizedDescription
        }
    }

    private func applyQuota(_ quota: AntigravityCLIQuota, confirmedEmail: String? = nil) throws {
        guard let profile = pendingProfile else { throw AntigravityCLIQuota.Failure.isolationUnavailable }
        if let expectedEmail, let email = quota.email ?? confirmedEmail ?? reportedCLIEmail,
           email.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(expectedEmail) != .orderedSame {
            throw AntigravityCLIQuota.Failure.accountMismatch
        }
        let next = try AntigravityCLISetupPhase.afterReading(quota, confirmedEmail: confirmedEmail, profile: profile)
        openError = nil
        phase = next
        if reported {
            setup?.discard()
            setup = nil
            pendingProfile = nil
            reportedCLIEmail = nil
            onRefresh()
        }
    }

    private func progress(_ label: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(label)
        }
        .foregroundStyle(AppColors.secondary)
    }

    @MainActor
    private func start(installIfMissing: Bool) async {
        guard !phase.isBusy else { return }
        let previous = phase
        phase = .openingTerminal
        defer { if case .openingTerminal = phase { phase = previous } }
        openError = nil
        pendingProfile = nil
        reportedCLIEmail = nil
        setup?.discard()
        setup = nil

        let next = AntigravityCLISetup(id: UUID())
        do {
            let workspace = NSWorkspace.shared
            guard let terminal = workspace.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
                openError = "找不到 macOS 的終端機。"
                return
            }
            let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
            let launcher = try next.prepare(executable: executable, installIfMissing: installIfMissing, isolated: true)
            setup = next
            _ = try await workspace.open([launcher], withApplicationAt: terminal, configuration: .init())
            phase = .checkingCLI
        } catch {
            next.discard()
            setup = nil
            openError = "無法開啟終端機。\(error.localizedDescription)"
        }
    }

    @MainActor
    private func waitForReport() async {
        guard let setup else { return }
        while !Task.isCancelled, self.setup?.id == setup.id {
            if !phase.isBusy {
                let ended = setup.sessionHasEnded
                var update = setup.receipt()
                if update?.result == .reported { update?.hasQuota = false }
                if let update, update != receipt {
                    phase = .receipt(update)
                }
                if ended {
                    let email = update?.result == .reported ? update?.email : nil
                    phase = .receipt(AntigravityCLISetupReceipt(result: .sessionEnded))
                    guard let profile = setup.isolatedProfile() else {
                        openError = AntigravityCLIQuota.Failure.isolationUnavailable.localizedDescription
                        return
                    }
                    await readQuota(profile: profile, reportedEmail: email)
                    return
                }
                if let result = update?.result, [.missingCLI, .installationFailed, .configurationFailed].contains(result) {
                    return
                }
            }
            do { try await Task.sleep(nanoseconds: 750_000_000) }
            catch { return }
        }
    }
}
