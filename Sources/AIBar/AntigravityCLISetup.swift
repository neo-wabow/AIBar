import Foundation

struct AntigravityCLISetupReceipt: Codable, Equatable {
    enum Result: String, Codable {
        case reported, missingCLI, installing, installationFailed, configurationFailed
        case waitingForReport, waitingForIdentity, captureFailed, sessionEnded
    }

    let result: Result
    var email: String?
    var hasQuota: Bool?
}

struct AntigravityCLISetup {
    static let environmentKey = "AIBAR_ANTIGRAVITY_SETUP_ID"

    let id: UUID
    var fileManager: FileManager = .default

    private var directory: URL {
        fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(".ai-usage/antigravity/setup", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private var receiptFile: URL {
        directory.appendingPathComponent("receipt.json")
    }

    private var sessionEndFile: URL {
        directory.appendingPathComponent("session-ended")
    }

    var sessionHasEnded: Bool {
        fileManager.fileExists(atPath: sessionEndFile.path)
    }

    var enrollmentStartedAt: Date? {
        (try? directory.resourceValues(forKeys: [.creationDateKey]))?.creationDate
    }

    private var settingsOverride: URL {
        directory.appendingPathComponent("settings-override.json")
    }

    var isolatedStatusLineSettings: URL {
        directory.appendingPathComponent("statusline.json")
    }

    private var profileFile: URL {
        directory.appendingPathComponent("cli-profile")
    }

    var isolatedHome: URL {
        AntigravityCLIProfile.home(for: id, fileManager: fileManager)
    }

    var usesIsolatedHome: Bool {
        fileManager.fileExists(atPath: isolatedHome.path)
    }

    func isolatedProfile() -> AntigravityCLIProfile? {
        guard let profile = profile(), profile.home.path == isolatedHome.path else { return nil }
        return AntigravityCLIProfile(id: id, executable: profile.executable)
    }

    func profile() -> (executable: URL, home: URL)? {
        guard let data = try? String(contentsOf: profileFile, encoding: .utf8) else { return nil }
        let paths = data.split(separator: "\n")
        guard paths.count == 2, paths.allSatisfy({ $0.hasPrefix("/") }) else { return nil }
        return (URL(fileURLWithPath: String(paths[0])), URL(fileURLWithPath: String(paths[1])))
    }

    func writeSettingsOverride(statusLine: [String: Any]) throws {
        guard let command = statusLine["command"] as? String else { throw CocoaError(.fileReadCorruptFile) }
        var statusLine = statusLine
        var configured = "export \(Self.environmentKey)=\(id.uuidString); " + command
        if usesIsolatedHome {
            let home = AntigravityCLI.shellQuote(fileManager.homeDirectoryForCurrentUser.path)
            configured = "export HOME=\(home); " + configured
        }
        statusLine["command"] = configured
        let data = try JSONSerialization.data(withJSONObject: ["statusLine": statusLine])
        try data.write(to: settingsOverride, options: .atomic)
    }

    func prepare(executable: URL, installIfMissing: Bool = false,
                 downloader: URL = URL(fileURLWithPath: "/usr/bin/curl"),
                 systemBinPaths: [String] = ["/opt/homebrew/bin", "/usr/local/bin"],
                 requiresTerminal: Bool = true, isolated: Bool = false) throws -> URL {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        if isolated {
            try fileManager.createDirectory(at: isolatedHome, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
        }
        let launcher = directory.appendingPathComponent("加入 Antigravity CLI 帳號.command")
        let systemPath = systemBinPaths.map { ":" + AntigravityCLI.shellQuote($0) }.joined()
        let script = """
        #!/bin/zsh -il
        umask 077
        receipt=\(AntigravityCLI.shellQuote(receiptFile.path))
        session_end=\(AntigravityCLI.shellQuote(sessionEndFile.path))
        report_status() {
            local temporary
            temporary=$(/usr/bin/mktemp "$receipt.XXXXXX" 2>/dev/null) || return
            printf '{"result":"%s"}\\n' "$1" > "$temporary"
            /bin/mv -f "$temporary" "$receipt"
        }
        export PATH="$PATH:$HOME/.local/bin:$HOME/.antigravity/bin"\(systemPath)
        install_agy() (
            local bin_dir="$HOME/.local/bin"
            local target="$bin_dir/agy"
            local staging
            local system_path=/usr/bin:/bin:/usr/sbin:/sbin
            if [[ -e "$target" || -L "$target" ]]; then
                print -u2 -r -- "已存在 $target，但它無法執行。請檢查該檔案的權限或連結。"
                return 1
            fi
            /bin/mkdir -p "$bin_dir" || return 1
            staging=$(/usr/bin/mktemp -d "$bin_dir/.aibar-agy.XXXXXX") || return 1
            trap '/bin/rm -rf -- "$staging"' EXIT
            \(AntigravityCLI.shellQuote(downloader.path)) --disable --proto '=https' --proto-redir '=https' \\
                --fail --silent --show-error --location --connect-timeout 10 --max-time 60 \\
                'https://antigravity.google/cli/install.sh' -o "$staging/install.sh" || return 1
            # The official bootstrap may update shell profiles. Keep its home
            # separate and publish only the verified executable.
            /usr/bin/env -i HOME="$staging" TMPDIR="$staging" PATH="$system_path" SHELL=/bin/bash \\
                /bin/bash "$staging/install.sh" || return 1
            local downloaded="$staging/.local/bin/agy"
            [[ -f "$downloaded" && -x "$downloaded" ]] || return 1
            /usr/bin/env -i HOME="$staging" TMPDIR="$staging" PATH="$system_path" AGY_CLI_DISABLE_AUTO_UPDATE=true \\
                "$downloaded" --version || return 1
            /bin/ln -h "$downloaded" "$target" || [[ -f "$target" && -x "$target" ]]
        )
        agy_path=$(whence -p agy)
        if [[ -z "$agy_path" ]]; then
            if [[ "\(installIfMissing ? "yes" : "no")" != yes ]]; then
                report_status missingCLI
                print -r -- "找不到 agy。請回到 AIBar 按「安裝 CLI 並繼續」。"
                exit 1
            fi
            report_status installing
            print -r -- "正在安裝 Google Antigravity CLI…"
            if ! install_agy; then
                report_status installationFailed
                print -u2 -r -- "安裝 agy 失敗。請確認上方訊息，再回到 AIBar 重試。"
                exit 1
            fi
            agy_path="$HOME/.local/bin/agy"
        fi
        agy_home="$HOME"
        agy_env=(/usr/bin/env \(Self.environmentKey)=\(id.uuidString))
        if [[ "\(isolated ? "yes" : "no")" == yes ]]; then
            agy_home=\(AntigravityCLI.shellQuote(isolatedHome.path))
            agy_env=(/usr/bin/env -i "HOME=$agy_home" PATH=/usr/bin:/bin:/usr/sbin:/sbin
                     "TERM=${TERM:-xterm-256color}" "LANG=${LANG:-en_US.UTF-8}" SHELL=/bin/zsh
                     AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1 AGY_CLI_DISABLE_AUTO_UPDATE=true)
        fi
        printf '%s\\n%s\\n' "$agy_path" "$agy_home" > \(AntigravityCLI.shellQuote(profileFile.path))
        if ! \(Self.environmentKey)=\(id.uuidString) \(AntigravityCLI.shellQuote(executable.path)) --add-antigravity-account; then
            report_status configurationFailed
            exit 1
        fi
        report_status waitingForReport
        print -r -- "登入要加入的 Google 帳號後，在 agy 輸入 /usage，再用 /exit 回到 AIBar。"
        agy_options=()
        settings_override=\(AntigravityCLI.shellQuote(settingsOverride.path))
        if [[ -f "$settings_override" ]] && "${agy_env[@]}" "$agy_path" --help 2>&1 | /usr/bin/grep -q -- '^[[:space:]]*--settings[[:space:]]'; then
            agy_options=(--settings "$settings_override")
        fi
        if [[ "\(isolated ? "yes" : "no")" == yes && ${#agy_options[@]} -eq 0 ]]; then
            report_status configurationFailed
            print -u2 -r -- "這個 agy 版本不支援本次登入設定，請更新 CLI 後重試。"
            exit 1
        fi
        if [[ "\(isolated ? "yes" : "no")" == yes ]] && ! cd -- "$agy_home"; then
            report_status configurationFailed
            exit 1
        fi
        if [[ "\(requiresTerminal ? "yes" : "no")" == yes ]]; then
            if ! { exec 3<>/dev/tty; } 2>/dev/null; then
                report_status configurationFailed
                print -u2 -r -- "找不到互動式終端機。請從 AIBar 重新開啟 CLI。"
                exit 1
            fi
            "${agy_env[@]}" "$agy_path" "${agy_options[@]}" <&3 >&3 2>&3
        else
            "${agy_env[@]}" "$agy_path" "${agy_options[@]}"
        fi
        session_status=$?
        : > "$session_end"
        exit $session_status
        """
        try script.write(to: launcher, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        return launcher
    }

    func receipt() -> AntigravityCLISetupReceipt? {
        guard let data = try? Data(contentsOf: receiptFile) else { return nil }
        return try? JSONDecoder().decode(AntigravityCLISetupReceipt.self, from: data)
    }

    func report(_ reading: AntigravityAccountReading) {
        let next = AntigravityCLISetupReceipt(
            result: .reported,
            email: reading.email,
            hasQuota: reading.usage(isLive: false, now: reading.capturedAt).antigravityRemaining(at: reading.capturedAt) != nil
        )
        write(next)
    }

    func reportStatus(_ result: AntigravityCLISetupReceipt.Result) {
        guard receipt()?.result != .reported else { return }
        write(AntigravityCLISetupReceipt(result: result))
    }

    private func write(_ next: AntigravityCLISetupReceipt) {
        guard fileManager.fileExists(atPath: directory.path), next != receipt(),
              let data = try? JSONEncoder().encode(next) else { return }
        try? data.write(to: receiptFile, options: .atomic)
    }

    func discard() {
        try? fileManager.removeItem(at: directory)
    }
}
