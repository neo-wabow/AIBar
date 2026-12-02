import Foundation
import Combine
import Dispatch
import SwiftUI

struct MenuBarStatusLine: Equatable {
    var symbolName: String
    var name: String
    var code: String
    var value: String

    var title: String {
        "\(name) \(value)"
    }
}

@MainActor
final class UsageStore: ObservableObject {
    @Published private(set) var snapshot = UsageSnapshot()
    @Published private(set) var isRefreshing = false
    @Published private(set) var nextRefreshAt = Date().addingTimeInterval(60)

    let preferences: DisplayPreferences

    private let refreshInterval: TimeInterval
    private let codexTimeout: TimeInterval
    private let collectCodex: @Sendable (ProviderUsage?) -> (usage: ProviderUsage, isLive: Bool)
    private let collectClaude: @Sendable () -> UsageSnapshot
    private let collectAntigravity: @Sendable () -> [ProviderUsage]
    private var lastLiveCodex: ProviderUsage?
    private var codexAttempt: UUID?
    private var codexWorker: Task<Void, Never>?
    private var codexDeadline: Task<Void, Never>?
    private var isRefreshingClaude = false
    private var isRefreshingAntigravity = false
    private var hasCompletedAntigravityRefresh = false
    private var antigravityRevision = 0
    private var refreshTimer: DispatchSourceTimer?
    private var preferenceCancellable: AnyCancellable?
    // Holds the process in an "active" state so macOS App Nap does not suspend the
    // background refresh timer/network while this menu-bar-only (LSUIElement) app is idle.
    private var backgroundActivity: NSObjectProtocol?

    /// The placeholder snapshot has no live data yet. Keep it separate from a
    /// later refresh so the popover can make the first load unambiguous without
    /// hiding already-visible usage while it updates.
    @Published private(set) var hasCompletedInitialRefresh = false

    var isLoadingInitialSnapshot: Bool {
        if preferences.mode == .antigravity {
            return isRefreshingAntigravity && !hasCompletedAntigravityRefresh
        }
        return isRefreshing && !hasCompletedInitialRefresh
    }

    var menuBarSymbol: String {
        if let lowest = menuBarRemainingValues().min(), lowest <= 20 {
            return "exclamationmark.triangle.fill"
        }
        if snapshot.errors.isEmpty {
            return "chart.bar.fill"
        }
        return "exclamationmark.triangle.fill"
    }

    var menuBarTitle: String {
        menuBarLines.map(\.title).joined(separator: " ")
    }

    var menuBarLines: [MenuBarStatusLine] {
        if isLoadingInitialSnapshot {
            return [
                MenuBarStatusLine(
                    symbolName: "arrow.triangle.2.circlepath",
                    name: "AI",
                    code: "AI",
                    value: "讀取中"
                )
            ]
        }

        let providers = Array(visibleProviders.prefix(2))
        let codes = MenuBarCodeResolver.resolve(for: providers)

        return zip(providers, codes).map { provider, code in
            guard let remaining = menuBarRemainingValue(for: provider) else {
                return MenuBarStatusLine(
                    symbolName: provider.kind.symbol,
                    name: provider.displayTitle,
                    code: code,
                    value: "--"
                )
            }
            return MenuBarStatusLine(
                symbolName: provider.kind.symbol,
                name: provider.displayTitle,
                code: code,
                value: "\(Int(remaining.rounded()))%"
            )
        }
    }

    var visibleProviders: [ProviderUsage] {
        let ordered = snapshot.orderedProviders(customOrder: preferences.providerOrder, mode: preferences.mode)
        let visible = ordered.filter {
            $0.kind != .antigravity || !preferences.hiddenAntigravityAccounts.contains($0.orderKey)
        }
        if visible.isEmpty, preferences.mode == .antigravity {
            var usage = ProviderUsage(kind: .antigravity)
            usage.note = "可從帳號設定開啟要顯示的 Antigravity 帳號。"
            return [usage]
        }
        return visible
    }

    var showsAntigravityCLIActions: Bool {
        preferences.mode.includes(.antigravity)
    }

    // Provider card metrics, shared with UsagePopover so the window height and the
    // scrollable list stay in sync as the number of accounts grows.
    static let providerRowHeight: CGFloat = 96
    static let providerRowSpacing: CGFloat = 8
    /// Extra height each per-model scoped row (e.g. Fable) adds to a card. Must stay
    /// in sync with `ProviderCard`'s own layout.
    static let scopedRowHeight: CGFloat = 29

    /// Rendered height of a single card, accounting for any per-model scoped rows.
    static func cardHeight(for usage: ProviderUsage) -> CGFloat {
        let scopedHeight = CGFloat(usage.scopedLimits.count) * scopedRowHeight
        if usage.kind == .antigravity {
            // The header and vertical padding take up 50 points on their own.
            return max(providerRowHeight, 50 + scopedHeight)
        }
        return providerRowHeight + scopedHeight
    }

    /// Pixel budget for the list before it starts scrolling: the cap number of
    /// base-height rows. Cards taller than the base (Fable etc.) eat into it, so a
    /// couple of tall cards can trigger scrolling sooner than the raw account count.
    private static func providerListCap(hasErrors: Bool) -> CGFloat {
        let cap = hasErrors ? 3 : 4
        return CGFloat(cap) * providerRowHeight + CGFloat(cap - 1) * providerRowSpacing
    }

    private static func providerListContentHeight(cardHeights: [CGFloat]) -> CGFloat {
        let heights = cardHeights.isEmpty ? [providerRowHeight] : cardHeights
        return heights.reduce(0, +) + CGFloat(max(heights.count - 1, 0)) * providerRowSpacing
    }

    /// Height of the (possibly scrolling) provider list. Uses each card's real
    /// height so tall cards aren't clipped, capped at the pixel budget above which
    /// the list scrolls.
    static func providerListHeight(cardHeights: [CGFloat], hasErrors: Bool) -> CGFloat {
        min(providerListContentHeight(cardHeights: cardHeights), providerListCap(hasErrors: hasErrors))
    }

    static func providerListScrolls(cardHeights: [CGFloat], hasErrors: Bool) -> Bool {
        providerListContentHeight(cardHeights: cardHeights) > providerListCap(hasErrors: hasErrors) + 0.5
    }

    var popoverSize: CGSize {
        CGSize(width: 400, height: ceil(popoverContentHeight))
    }

    /// Real rendered height of each visible provider card, in display order.
    var providerCardHeights: [CGFloat] {
        visibleProviders.map(Self.cardHeight(for:))
    }

    private var popoverContentHeight: CGFloat {
        let providerListHeight = Self.providerListHeight(
            cardHeights: providerCardHeights,
            hasErrors: !snapshot.errors.isEmpty
        )
        let controlsHeight: CGFloat = 41
        let footerHeight: CGFloat = 28
        let verticalPadding: CGFloat = 24
        let errorHeight: CGFloat = snapshot.errors.isEmpty ? 0 : min(86, 32 + CGFloat(snapshot.errors.count) * 17)
        let cliActionsHeight: CGFloat = showsAntigravityCLIActions ? 25 : 0
        let sectionCount = (snapshot.errors.isEmpty ? 3 : 4) + (showsAntigravityCLIActions ? 1 : 0)
        let sectionSpacing = CGFloat(sectionCount - 1) * 9

        return verticalPadding + providerListHeight + controlsHeight + footerHeight + errorHeight + cliActionsHeight + sectionSpacing
    }

    init(
        preferences: DisplayPreferences = .shared,
        refreshInterval: TimeInterval = 60,
        codexTimeout: TimeInterval = 35,
        collectCodex: @escaping @Sendable (ProviderUsage?) -> (usage: ProviderUsage, isLive: Bool) = {
            UsageCollector().collectCodex(previousLive: $0)
        },
        collectClaude: @escaping @Sendable () -> UsageSnapshot = { UsageCollector().collectClaude() },
        collectAntigravity: @escaping @Sendable () -> [ProviderUsage] = {
            AntigravityUsage(fileManager: .default, readCLIQuota: { try AntigravityCLIQuota.read() },
                             readCLIProfileQuota: { try AntigravityCLIQuota.read(profile: $0) }).collect()
        }
    ) {
        self.preferences = preferences
        self.refreshInterval = refreshInterval
        self.codexTimeout = codexTimeout
        self.collectCodex = collectCodex
        self.collectClaude = collectClaude
        self.collectAntigravity = collectAntigravity
        nextRefreshAt = Date().addingTimeInterval(refreshInterval)

        // Prevent App Nap from freezing the periodic refresh while the app sits idle in
        // the menu bar. We still allow the system to sleep normally; on wake AppDelegate
        // triggers an immediate refresh.
        backgroundActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .suddenTerminationDisabled],
            reason: "Periodic AI usage polling"
        )

        // A dispatch timer does not depend on the main RunLoop's current mode, which
        // makes periodic refreshes reliable while this menu-bar app sits idle.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now() + refreshInterval,
            repeating: refreshInterval,
            leeway: .seconds(2)
        )
        timer.setEventHandler { [weak self] in
            Task {
                guard let self else { return }
                self.nextRefreshAt = Date().addingTimeInterval(self.refreshInterval)
                await self.refresh()
            }
        }
        refreshTimer = timer
        timer.resume()

        preferenceCancellable = preferences.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    deinit {
        codexDeadline?.cancel()
        codexWorker?.cancel()
        refreshTimer?.setEventHandler {}
        refreshTimer?.cancel()
        if let backgroundActivity {
            ProcessInfo.processInfo.endActivity(backgroundActivity)
        }
    }

    func refresh() async {
        startCodexRefresh()
        startAntigravityRefresh()

        guard !isRefreshingClaude else { return }
        isRefreshingClaude = true
        isRefreshing = true
        let collect = collectClaude
        let result = await Task.detached(priority: .utility) { collect() }.value
        var updated = snapshot
        updated.claude = result.claude
        updated.claudeAccounts = result.claudeAccounts
        updated.errors = result.errors
        snapshot = updated
        isRefreshingClaude = false
        updateRefreshState()
    }

    private func startAntigravityRefresh() {
        guard !isRefreshingAntigravity else { return }
        isRefreshingAntigravity = true
        isRefreshing = true
        let collect = collectAntigravity
        let revision = antigravityRevision
        Task.detached(priority: .utility) { [weak self] in
            let usage = collect()
            await self?.finishAntigravityRefresh(usage, revision: revision)
        }
    }

    func removeAntigravityCLIAccount(_ email: String, cache: AntigravityAccountCache = .init(fileManager: .default)) throws {
        try cache.removeCLIAccount(email)
        antigravityRevision += 1
        var updated = snapshot
        updated.antigravityAccounts = updated.antigravityAccounts.compactMap { account in
            guard account.accountName?.caseInsensitiveCompare(email) == .orderedSame else { return account }
            if account.antigravitySource == .desktop {
                var account = account
                account.antigravityCLIReading = nil
                account.isAntigravityCLILive = false
                account.antigravityCLISyncError = nil
                return account
            }
            guard let desktop = account.antigravityDesktopReading else {
                preferences.setAntigravityAccount(account.orderKey, visible: true)
                return nil
            }
            var remaining = desktop.usage(isLive: false, now: Date())
            remaining.antigravityDesktopReading = desktop
            return remaining
        }
        if updated.antigravityAccounts.isEmpty {
            updated.antigravityAccounts = [ProviderUsage(kind: .antigravity)]
        }
        snapshot = updated
    }

    private func finishAntigravityRefresh(_ accounts: [ProviderUsage], revision: Int) {
        isRefreshingAntigravity = false
        guard revision == antigravityRevision else {
            startAntigravityRefresh()
            return
        }
        var updated = snapshot
        updated.antigravityAccounts = accounts
        snapshot = updated
        hasCompletedAntigravityRefresh = true
        updateRefreshState()
    }

    private func startCodexRefresh() {
        guard codexAttempt == nil else { return }
        let attempt = UUID()
        codexAttempt = attempt
        isRefreshing = true

        let collect = collectCodex
        let previous = lastLiveCodex
        codexWorker = Task.detached(priority: .utility) { [weak self] in
            let result = collect(previous)
            guard !Task.isCancelled else { return }
            await self?.finishCodexRefresh(attempt, usage: result.usage, isLive: result.isLive)
        }
        codexDeadline = Task { [weak self, codexTimeout] in
            do {
                try await Task.sleep(nanoseconds: UInt64(codexTimeout * 1_000_000_000))
            } catch {
                return
            }
            self?.timeOutCodexRefresh(attempt)
        }
    }

    private func timeOutCodexRefresh(_ attempt: UUID) {
        guard codexAttempt == attempt else { return }
        codexWorker?.cancel()
        var usage = snapshot.codex
        usage.primaryLimit = nil
        usage.secondaryLimit = nil
        usage.rateLimitCapturedAt = nil
        usage.planType = nil
        usage.accountName = nil
        let reason = "Codex 額度查詢逾時"
        usage.note = "\(reason)，稍後自動重試。"
        usage.retainCodexQuota(from: lastLiveCodex, at: Date(), reason: reason)
        finishCodexRefresh(attempt, usage: usage, isLive: false)
    }

    private func finishCodexRefresh(_ attempt: UUID, usage: ProviderUsage, isLive: Bool) {
        // An expired attempt can finish after a newer one has already started.
        guard codexAttempt == attempt else { return }
        codexDeadline?.cancel()
        codexDeadline = nil
        codexWorker = nil
        codexAttempt = nil
        if isLive {
            lastLiveCodex = usage
        }

        var updated = snapshot
        updated.codex = usage
        updated.capturedAt = Date()
        snapshot = updated
        hasCompletedInitialRefresh = true
        updateRefreshState()
    }

    private func updateRefreshState() {
        isRefreshing = codexAttempt != nil || isRefreshingClaude || isRefreshingAntigravity
    }

    private func menuBarRemainingValues() -> [Double] {
        visibleProviders.compactMap(menuBarRemainingValue)
    }

    private func menuBarRemainingValue(for usage: ProviderUsage) -> Double? {
        if usage.kind == .antigravity { return usage.antigravityRemaining() }
        // Expired or unsynced windows cannot represent the current allowance.
        if let primary = usage.primaryLimit, !primary.isExpired { return primary.remainingPercent }
        if let secondary = usage.secondaryLimit, !secondary.isExpired { return secondary.remainingPercent }
        return nil
    }
}
