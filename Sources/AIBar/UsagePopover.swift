import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct UsagePopover: View {
    @ObservedObject var store: UsageStore
    var onManageAccounts: (ProviderKind?) -> Void = { _ in }
    let onQuit: () -> Void
    @State private var draggedKey: String?

    private let providerRowSpacing = UsageStore.providerRowSpacing

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    AppColors.backgroundTop,
                    AppColors.backgroundBottom
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            if store.isLoadingInitialSnapshot {
                initialLoadingView
            } else {
                VStack(spacing: 9) {
                    ScrollView(.vertical, showsIndicators: listScrolls) {
                        VStack(spacing: providerRowSpacing) {
                            ForEach(store.visibleProviders) { provider in
                                providerCard(for: provider)
                            }
                        }
                    }
                    .frame(height: providerListHeight)

                    displayControls

                    if store.showsAntigravityCLIActions {
                        antigravityCLIActions
                    }

                    footer

                    if !store.snapshot.errors.isEmpty {
                        errorPanel
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .environment(\.colorScheme, .light)
        .onAppear {
            Task { await store.refresh() }
        }
    }

    private var initialLoadingView: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.regular)
            Text("正在讀取使用額度")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(AppColors.ink)
            Text("首次載入可能需要幾秒鐘")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(AppColors.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("正在讀取使用額度")
    }

    private var providerListHeight: CGFloat {
        UsageStore.providerListHeight(
            cardHeights: store.providerCardHeights,
            hasErrors: !store.snapshot.errors.isEmpty
        )
    }

    private var listScrolls: Bool {
        UsageStore.providerListScrolls(
            cardHeights: store.providerCardHeights,
            hasErrors: !store.snapshot.errors.isEmpty
        )
    }

    private var displayControls: some View {
        HStack(spacing: 10) {
            Text("顯示")
                .frame(width: 34, alignment: .leading)
            Picker("顯示", selection: displayModeBinding) {
                ForEach(ProviderDisplayMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
        }
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(AppColors.secondary)
        .controlSize(.small)
        .padding(.top, 7)
    }

    private var displayModeBinding: Binding<ProviderDisplayMode> {
        Binding(
            get: { store.preferences.mode },
            set: { store.preferences.mode = $0 }
        )
    }

    private var antigravityCLIActions: some View {
        HStack {
            Button {
                onManageAccounts(.antigravity)
            } label: {
                Label("Antigravity CLI 帳號", systemImage: "terminal")
            }
            .buttonStyle(.link)
            .controlSize(.small)
            Spacer()
        }
        .frame(height: 25)
    }

    private var footer: some View {
        HStack(spacing: 9) {
            Button {
                Task { await store.refresh() }
            } label: {
                Group {
                    if store.isRefreshing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 15, weight: .semibold))
                    }
                }
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .disabled(store.isRefreshing)
            .help("重新整理")

            Text(
                store.isRefreshing
                    ? "正在更新額度…"
                    : "下次更新 \(DateFormatters.timeWithSeconds.string(from: store.nextRefreshAt))"
            )
                .lineLimit(1)

            Spacer()

            Text(AppVersion.display)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .lineLimit(1)
                .help("AIBar 版本與建置編號")

            Button {
                onManageAccounts(nil)
            } label: {
                Image(systemName: "person.2.badge.plus")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .help("帳號設定")

            Button(action: onQuit) {
                Image(systemName: "power")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .help("離開 AIBar")
        }
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(AppColors.secondary)
    }

    private var errorPanel: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("讀取時發生問題", systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(red: 0.70, green: 0.15, blue: 0.15))
            ForEach(store.snapshot.errors, id: \.self) { error in
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(AppColors.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(9)
        .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(.red.opacity(0.18), lineWidth: 1)
        )
    }

    private var claudeAccountCount: Int {
        store.visibleProviders.filter { $0.kind == .claude }.count
    }

    private var canReorderProviders: Bool {
        store.visibleProviders.count >= 2
    }

    @ViewBuilder
    private func providerCard(for provider: ProviderUsage) -> some View {
        let accent: Color = switch provider.kind {
        case .codex: AppColors.codexAccent
        case .claude: AppColors.claudeAccent
        case .antigravity: AppColors.antigravityAccent
        }
        let card = ProviderCard(
            usage: provider,
            accent: accent,
            showsDragHandle: canReorderProviders,
            showsAccountName: provider.kind == .antigravity || (provider.kind == .claude && claudeAccountCount >= 2)
        )

        if canReorderProviders {
            card
                .onDrag {
                    draggedKey = provider.orderKey
                    return NSItemProvider(object: provider.orderKey as NSString)
                }
                .onDrop(
                    of: [UTType.text],
                    delegate: ProviderReorderDropDelegate(
                        targetKey: provider.orderKey,
                        draggedKey: $draggedKey,
                        currentOrder: {
                            store.snapshot.orderedProviders(customOrder: store.preferences.providerOrder, mode: .all)
                                .map(\.orderKey)
                        },
                        preferences: store.preferences
                    )
                )
        } else {
            card
        }
    }

}

private struct ProviderReorderDropDelegate: DropDelegate {
    let targetKey: String
    @Binding var draggedKey: String?
    let currentOrder: () -> [String]
    let preferences: DisplayPreferences

    func validateDrop(info: DropInfo) -> Bool {
        guard let draggedKey else { return false }
        return draggedKey != targetKey
    }

    func dropEntered(info: DropInfo) {
        guard let draggedKey, draggedKey != targetKey else { return }
        preferences.move(draggedKey, before: targetKey, in: currentOrder())
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggedKey = nil
        return true
    }
}
