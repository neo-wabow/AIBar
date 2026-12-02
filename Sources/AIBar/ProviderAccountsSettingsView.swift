import SwiftUI

struct ProviderAccountsSettingsView: View {
    let claudeStore: ClaudeAccountsStore
    @ObservedObject var usageStore: UsageStore
    @ObservedObject var controller: AccountsWindowController
    let onChange: () -> Void
    let onBack: () -> Void

    var body: some View {
        TabView(selection: $controller.selection) {
            AccountsSettingsView(store: claudeStore, onChange: onChange, onBack: onBack)
                .tabItem { Text("Claude") }
                .tag(ProviderKind.claude)
            AntigravityAccountsSettingsView(
                accounts: usageStore.snapshot.antigravityAccounts.filter { $0.accountName != nil || $0.isUnnamedAntigravityCLI },
                preferences: usageStore.preferences,
                onRemoveCLIAccount: { try usageStore.removeAntigravityCLIAccount($0) },
                onRefresh: onChange,
                onBack: onBack
            )
            .tabItem { Text("Antigravity") }
            .tag(ProviderKind.antigravity)
        }
        .environment(\.colorScheme, .light)
    }
}

private struct AntigravityAccountsSettingsView: View {
    let accounts: [ProviderUsage]
    @ObservedObject var preferences: DisplayPreferences
    let onRemoveCLIAccount: (String) throws -> Void
    let onRefresh: () -> Void
    let onBack: () -> Void
    @State private var showsCLISetup = false
    @State private var cliSetupEmail: String?
    @State private var removalTarget: String?
    @State private var removalError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button(action: onBack) { Label("用量", systemImage: "chevron.left") }
                .buttonStyle(.plain)
                .foregroundStyle(AppColors.antigravityAccent)
                .keyboardShortcut(.cancelAction)

            HStack {
                Text("Antigravity 帳號").font(.system(size: 17, weight: .bold))
                Spacer()
                Button("重新整理", action: onRefresh)
                    .controlSize(.small)
            }

            HStack(spacing: 8) {
                Button("加入 CLI 帳號…") { openCLISetup() }
                    .buttonStyle(.borderedProminent)
                    .tint(AppColors.antigravityAccent)
            }
            .controlSize(.small)

            if let removalError {
                Text(removalError)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
            }

            if accounts.isEmpty {
                Text("尚未同步任何 Antigravity 帳號。")
                    .font(.system(size: 12))
                    .foregroundStyle(AppColors.tertiary)
                Spacer()
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(accounts.enumerated()), id: \.element.id) { index, account in
                            if index > 0 { Divider() }
                            accountRow(account)
                        }
                    }
                    .padding(.horizontal, 12)
                    .background(AppColors.panel, in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            LinearGradient(colors: [AppColors.backgroundTop, AppColors.backgroundBottom],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        )
        .sheet(isPresented: $showsCLISetup) {
            AntigravityCLISetupView(expectedEmail: cliSetupEmail, onRefresh: onRefresh)
        }
        .alert("移除 CLI 帳號？", isPresented: Binding(
            get: { removalTarget != nil },
            set: { if !$0 { removalTarget = nil } }
        ), presenting: removalTarget) { email in
            Button("移除 CLI 帳號", role: .destructive) { removeCLIAccount(email) }
            Button("取消", role: .cancel) {}
        } message: { email in
            Text("將刪除 AIBar 中 \(email) 的 CLI 額度快照。Google 登入及桌面版帳號會保留。")
        }
    }

    private func accountRow(_ account: ProviderUsage) -> some View {
        let accountTitle = account.accountName ?? "目前 CLI"
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Text(accountTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Toggle("顯示", isOn: Binding(
                    get: { !preferences.hiddenAntigravityAccounts.contains(account.orderKey) },
                    set: { preferences.setAntigravityAccount(account.orderKey, visible: $0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .accessibilityLabel("顯示 \(accountTitle)")
                if account.antigravityCLIReading != nil, let email = account.accountName {
                    Button("移除 CLI…", role: .destructive) { removalTarget = email }
                        .controlSize(.small)
                        .accessibilityLabel("移除 CLI 帳號 \(email)")
                }
            }
            if account.antigravitySource == .desktop, let note = account.note {
                Text(note)
            } else if let desktop = account.antigravityDesktopReading {
                Text("桌面版上次同步於 \(DateFormatters.reset.string(from: desktop.capturedAt))")
            }
            if account.isUnnamedAntigravityCLI, let time = account.rateLimitCapturedAt {
                cliLimits(account.scopedLimits, source: "CLI 即時 · 未回傳 Email", capturedAt: time)
            } else if let reading = account.antigravityCLIReading {
                let source = reading.quotaSource == .cliImport ? "CLI 舊版快照"
                    : (account.isAntigravityCLILive ? "CLI 即時" : "CLI 回報")
                cliLimits(reading.displayLimits(at: Date()), source: source, capturedAt: reading.capturedAt)
                if reading.cliProfile == nil || account.antigravityCLISyncError != nil {
                    HStack {
                        Text(account.antigravityCLISyncError ?? "尚未連結自動更新")
                        Spacer()
                        Button(reading.cliProfile == nil ? "連結…" : "重新登入…") { openCLISetup(for: reading.email) }
                            .controlSize(.small)
                    }
                }
            } else {
                Text("CLI 尚未收到額度").foregroundStyle(AppColors.tertiary)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(AppColors.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, 10)
    }

    private func removeCLIAccount(_ email: String) {
        do {
            try onRemoveCLIAccount(email)
            removalError = nil
        } catch {
            removalError = "無法完整移除 CLI 帳號。\(error.localizedDescription)"
            onRefresh()
        }
    }

    private func openCLISetup(for email: String? = nil) {
        cliSetupEmail = email
        showsCLISetup = true
    }

    @ViewBuilder
    private func cliLimits(_ limits: [ScopedLimit], source: String, capturedAt: Date) -> some View {
        Divider()
        Text("\(source) · \(DateFormatters.reset.string(from: capturedAt))")
            .fontWeight(.semibold)
            .foregroundStyle(AppColors.antigravityAccent)
        if limits.isEmpty {
            Text("CLI 已收到帳號，尚未收到額度")
        } else {
            ForEach(Array(limits.enumerated()), id: \.offset) { _, limit in
                HStack {
                    Text(limit.label)
                    Spacer()
                    Text(limit.window.isExpired ? "待更新" : TokenFormat.percent(limit.window.remainingPercent))
                        .monospacedDigit()
                }
            }
        }
    }
}
