import Combine
import Foundation

enum ProviderDisplayMode: String, CaseIterable, Identifiable {
    case all
    case codex
    case claude
    case antigravity

    var id: String { rawValue }

    var title: String {
        ProviderKind(rawValue: rawValue)?.title ?? "全部"
    }

    func includes(_ kind: ProviderKind) -> Bool {
        self == .all || rawValue == kind.rawValue
    }
}

final class DisplayPreferences: ObservableObject {
    static let shared = DisplayPreferences()

    @Published var mode: ProviderDisplayMode {
        didSet {
            defaults.set(mode.rawValue, forKey: Self.modeKey)
        }
    }

    /// User's custom card order, as a list of `ProviderUsage.orderKey`s. Unknown
    /// (newly-appeared) providers sort after known ones, preserving their natural
    /// order until dragged.
    @Published var providerOrder: [String] {
        didSet {
            defaults.set(providerOrder, forKey: Self.orderKey)
        }
    }

    @Published private(set) var hiddenAntigravityAccounts: Set<String> {
        didSet {
            defaults.set(hiddenAntigravityAccounts.sorted(), forKey: Self.hiddenAntigravityKey)
        }
    }

    private static let modeKey = "display.mode"
    private static let orderKey = "display.providerOrder"
    private static let hiddenAntigravityKey = "display.hiddenAntigravityAccounts"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        mode = ProviderDisplayMode(rawValue: defaults.string(forKey: Self.modeKey) ?? "") ?? .all
        providerOrder = defaults.stringArray(forKey: Self.orderKey) ?? []
        hiddenAntigravityAccounts = Set(defaults.stringArray(forKey: Self.hiddenAntigravityKey) ?? [])
    }

    func setAntigravityAccount(_ id: String, visible: Bool) {
        if visible {
            hiddenAntigravityAccounts.remove(id)
        } else {
            hiddenAntigravityAccounts.insert(id)
        }
    }

    /// Reorders `source` to sit just before `target`, using the currently displayed
    /// order as the basis, then persists the full order.
    func move(_ source: String, before target: String, in currentOrder: [String]) {
        guard source != target else { return }
        var order = currentOrder
        guard let from = order.firstIndex(of: source) else { return }
        order.remove(at: from)
        let insertAt = order.firstIndex(of: target) ?? order.count
        order.insert(source, at: insertAt)
        providerOrder = order
    }
}

extension UsageSnapshot {
    func orderedProviders(customOrder: [String], mode: ProviderDisplayMode) -> [ProviderUsage] {
        let all = providers.filter { mode.includes($0.kind) }
        func rank(_ usage: ProviderUsage) -> Int {
            if let index = customOrder.firstIndex(of: usage.orderKey) { return index }
            // Keep the Antigravity slot selected in earlier AIBar builds.
            if usage.kind == .antigravity, let index = customOrder.firstIndex(of: "antigravity") { return index }
            return Int.max
        }
        return all.enumerated().sorted { lhs, rhs in
            let li = rank(lhs.element)
            let ri = rank(rhs.element)
            if li != ri { return li < ri }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }
}
