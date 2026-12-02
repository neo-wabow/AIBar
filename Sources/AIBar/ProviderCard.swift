import SwiftUI

struct ProviderCard: View {
    let usage: ProviderUsage
    let accent: Color
    let showsDragHandle: Bool
    /// Show the account name/email as the title (only when it helps disambiguate,
    /// i.e. more than one account of this provider). Otherwise the provider name.
    var showsAccountName: Bool = false
    @State private var isShowingNote = false

    private var primaryRemaining: Double? { usage.primaryLimit?.remainingPercent }
    private var secondaryRemaining: Double? { usage.secondaryLimit?.remainingPercent }
    /// Drives the card's background/border tint. Prefer a live window; an expired
    /// window carries a stale pre-reset value that shouldn't recolour the card.
    private var displayedRemaining: Double? {
        if usage.kind == .antigravity { return usage.antigravityRemaining() }
        if let primary = usage.primaryLimit, !primary.isExpired { return primary.remainingPercent }
        if let secondary = usage.secondaryLimit, !secondary.isExpired { return secondary.remainingPercent }
        return primaryRemaining ?? secondaryRemaining
    }

    private var cardHeight: CGFloat {
        UsageStore.cardHeight(for: usage)
    }

    private var cardTitle: String {
        if usage.isUnnamedAntigravityCLI { return usage.displayTitle }
        if showsAccountName, let accountName = usage.accountName, !accountName.isEmpty, accountName != "default" {
            return accountName
        }
        return usage.kind.title
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            header

            if let relogin = usage.claudeRelogin {
                ReloginRow(target: relogin, accent: accent)
            }

            if usage.kind != .antigravity, usage.claudeRelogin == nil,
               usage.kind != .codex || usage.primaryLimit != nil {
                MeterRow(
                    label: limitLabel(for: usage.primaryLimit, fallback: "5 小時"),
                    remaining: primaryRemaining,
                    resetAt: usage.primaryLimit?.resetsAt,
                    isExpired: usage.primaryLimit?.isExpired == true,
                    accent: accent,
                    unavailableText: unavailableText
                )
            }

            if usage.kind != .antigravity, usage.claudeRelogin == nil,
               usage.kind != .codex || usage.secondaryLimit != nil {
                MeterRow(
                    label: limitLabel(for: usage.secondaryLimit, fallback: "一週"),
                    remaining: secondaryRemaining,
                    resetAt: usage.secondaryLimit?.resetsAt,
                    isExpired: usage.secondaryLimit?.isExpired == true,
                    accent: accent,
                    unavailableText: unavailableText
                )
            }

            if usage.kind != .claude && !usage.hasOfficialLimits {
                MeterRow(
                    label: usage.kind == .codex ? "一週" : "額度",
                    remaining: nil,
                    resetAt: nil,
                    isExpired: false,
                    accent: accent,
                    unavailableText: "未同步"
                )
            }

            ForEach(Array(usage.scopedLimits.enumerated()), id: \.offset) { _, scoped in
                MeterRow(
                    label: scoped.label,
                    remaining: scoped.window.remainingPercent,
                    resetAt: scoped.window.resetsAt,
                    isExpired: scoped.window.isExpired,
                    accent: accent,
                    unavailableText: unavailableText,
                    labelWidth: usage.kind == .antigravity ? 128 : 42
                )
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity)
        .frame(height: cardHeight)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(limitColor(displayedRemaining).opacity((displayedRemaining ?? 100) <= 45 ? 0.35 : 0.10), lineWidth: 1)
        )
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: usage.kind.symbol)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(accent, in: Circle())

            Text(cardTitle)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(AppColors.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(usage.displayTitle)

            if let note = usage.note {
                Button {
                    isShowingNote.toggle()
                } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(AppColors.tertiary)
                }
                .buttonStyle(.plain)
                .help("點擊查看狀態說明")
                .accessibilityLabel("狀態說明")
                .popover(isPresented: $isShowingNote, arrowEdge: .top) {
                    Text(note)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.94))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: 220, alignment: .leading)
                        .padding(12)
                }
            }

            Spacer(minLength: 4)

            if usage.kind == .antigravity, usage.accountName != nil || usage.isUnnamedAntigravityCLI {
                Text(antigravitySyncLabel)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(usage.isAntigravityLive ? accent : AppColors.tertiary)
                if usage.antigravitySource == .desktop, usage.antigravityCLIReading != nil {
                    Text("另有 CLI")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(accent)
                        .help("在 Antigravity 帳號設定查看 CLI 額度")
                }
            }

            if showsDragHandle {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(AppColors.tertiary)
                    .help("拖曳調整順序")
            }
        }
    }

    private var antigravitySyncLabel: String {
        if usage.antigravitySource == .cli, usage.isAntigravityLive { return "CLI 即時" }
        if usage.isAntigravityLive { return "已同步" }
        if usage.scopedLimits.isEmpty { return "未同步" }
        if usage.antigravitySource == .cliImport { return "CLI 舊版快照" }
        return usage.antigravitySource == .cli ? "CLI 回報" : "上次同步"
    }

    private var unavailableText: String {
        usage.hasOfficialLimits ? "重置 --" : "未同步"
    }

    private func limitLabel(for limit: RateWindow?, fallback: String) -> String {
        guard let minutes = limit?.windowMinutes, minutes > 0 else { return fallback }
        if minutes == 7 * 24 * 60 { return "一週" }
        if minutes % (24 * 60) == 0 { return "\(minutes / (24 * 60)) 天" }
        if minutes % 60 == 0 { return "\(minutes / 60) 小時" }
        return "\(minutes) 分鐘"
    }

    private var cardBackground: Color {
        if !usage.hasOfficialLimits {
            return Color(red: 0.96, green: 0.97, blue: 0.98)
        }
        guard let remaining = displayedRemaining else { return AppColors.panel }
        if remaining <= 20 { return Color(red: 1.00, green: 0.94, blue: 0.93) }
        if remaining <= 45 { return Color(red: 1.00, green: 0.97, blue: 0.90) }
        return AppColors.panel
    }

    private func limitColor(_ value: Double?) -> Color {
        guard let value else { return AppColors.tertiary }
        if value <= 20 { return Color(red: 0.88, green: 0.18, blue: 0.16) }
        if value <= 45 { return Color(red: 0.92, green: 0.50, blue: 0.12) }
        return accent
    }
}

/// Stands in for the meters once a login can no longer be refreshed: its numbers
/// would never move again, so the card asks for the one action that helps.
private struct ReloginRow: View {
    let target: ClaudeReloginTarget
    let accent: Color

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color(red: 0.92, green: 0.50, blue: 0.12))

            VStack(alignment: .leading, spacing: 3) {
                Text("登入已過期，請重新登入")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AppColors.ink)
                Text(ClaudeConfigPath.store(target.configDir) ?? "~/.claude")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AppColors.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            Button("重新登入") {
                ClaudeLoginLauncher.openRelogin(target)
            }
            .buttonStyle(.borderedProminent)
            .tint(accent)
            .controlSize(.small)
            .help("開啟終端機，在瀏覽器重新登入這個帳號")
        }
    }
}

private struct MeterRow: View {
    let label: String
    let remaining: Double?
    let resetAt: Date?
    let isExpired: Bool
    let accent: Color
    let unavailableText: String
    var labelWidth: CGFloat = 42

    var body: some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(AppColors.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: labelWidth, alignment: .leading)

            UsageProgressBar(value: progressValue, fill: displayColor)
                .frame(height: 7)
                .frame(maxWidth: .infinity)

            Text(percentText)
                .font(.system(size: 16, weight: .semibold, design: .rounded))
                .foregroundStyle(displayColor)
                .frame(width: 46, alignment: .trailing)
                .lineLimit(1)
                .minimumScaleFactor(0.7)

            Text(resetText)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(AppColors.tertiary)
                .frame(width: 72, alignment: .trailing)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .help(isExpired ? "此視窗已過重置時間,顯示的是重置前的最後數值;下次活動後更新" : "")
    }

    private var progressValue: Double {
        guard let remaining else { return 0 }
        return min(max(remaining / 100, 0), 1)
    }

    private var percentText: String {
        guard let remaining else { return "--" }
        return TokenFormat.percent(remaining)
    }

    private var resetText: String {
        if isExpired { return "待更新" }
        guard remaining != nil else { return unavailableText }
        guard let resetAt else { return "重置 --" }
        return "重置 \(DateFormatters.resetString(resetAt))"
    }

    private var displayColor: Color {
        isExpired ? limitColor.opacity(0.45) : limitColor
    }

    private var limitColor: Color {
        guard let remaining else { return AppColors.tertiary }
        if remaining <= 20 { return Color(red: 0.88, green: 0.18, blue: 0.16) }
        if remaining <= 45 { return Color(red: 0.92, green: 0.50, blue: 0.12) }
        return accent
    }
}

private struct UsageProgressBar: View {
    let value: Double
    let fill: Color

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(AppColors.tile)
                if value > 0 {
                    Capsule()
                        .fill(fill)
                        .frame(width: max(3, proxy.size.width * value))
                }
            }
        }
    }
}
