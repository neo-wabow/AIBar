import AppKit
import Combine
import SwiftUI

extension Notification.Name {
    /// Posted when the accounts window regains focus, so the pane rescans and
    /// picks up an account the user just logged into via the Terminal flow.
    static let aibarAccountsRescan = Notification.Name("aibarAccountsRescan")
}

/// Hosts the accounts settings pane in a small standalone window, opened from the
/// popover. A menu-bar (accessory) app has no normal window, so this activates the
/// app and brings the window forward explicitly.
@MainActor
final class AccountsWindowController: NSObject, NSWindowDelegate, ObservableObject {
    static let shared = AccountsWindowController()

    private var window: NSWindow?
    @Published var selection = ProviderKind.claude

    func show(
        store: ClaudeAccountsStore,
        usageStore: UsageStore,
        select provider: ProviderKind?,
        onChange: @escaping () -> Void,
        onBack: @escaping () -> Void
    ) {
        if let provider {
            selection = provider
        } else if window == nil {
            selection = usageStore.preferences.mode == .antigravity ? .antigravity : .claude
        }
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        let hosting = NSHostingController(
            rootView: ProviderAccountsSettingsView(
                claudeStore: store, usageStore: usageStore, controller: self, onChange: onChange, onBack: onBack
            )
        )
        let window = NSWindow(contentViewController: hosting)
        window.title = "AIBar 帳號設定"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        // The pane uses the popover's light visual language; match the titlebar.
        window.appearance = NSAppearance(named: .aqua)
        window.setContentSize(NSSize(width: 460, height: 520))
        window.center()
        window.delegate = self
        self.window = window

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        guard let window else { return }
        for sheet in window.sheets {
            window.endSheet(sheet, returnCode: .cancel)
        }
        window.close()
    }

    var isVisible: Bool {
        window?.isVisible == true
    }

    func windowDidBecomeKey(_ notification: Notification) {
        NotificationCenter.default.post(name: .aibarAccountsRescan, object: nil)
    }
}
