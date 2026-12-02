import Foundation

final class CodexQuotaTests {
    private var directory: URL!
    private let fixture = Data(#"{"auth_mode":"chatgpt","tokens":{"access_token":"test-token","account_id":"test-workspace","refresh_token":"do-not-touch"},"extra":"preserve"}"#.utf8)
    private let quota = Data(#"{"email":"test@example.invalid","plan_type":"pro","rate_limit":{"primary_window":{"used_percent":14,"limit_window_seconds":604800,"reset_at":2000000000},"secondary_window":null},"additional_rate_limits":[{"rate_limit":{"primary_window":{"used_percent":99}}}]}"#.utf8)

    func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testExistingLoginWorksWithoutCodexExecutableAndIsUnchanged() throws {
        let auth = directory.appendingPathComponent("auth.json")
        try fixture.write(to: auth)
        var client = CodexQuotaClient(credentials: CodexCredentialStore(home: directory), now: Date(timeIntervalSince1970: 1_900_000_000))
        client.send = { request in
            try expectEqual(request.url, CodexQuotaClient.usageURL)
            try expectEqual(request.httpMethod, "GET")
            try expectEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
            try expectEqual(request.value(forHTTPHeaderField: "ChatGPT-Account-Id"), "test-workspace")
            try expectNil(request.httpBody)
            return (self.quota, 200)
        }
        let result = try client.fetch()
        try expectEqual(result.primary?.remainingPercent, 86)
        try expectEqual(result.primary?.windowMinutes, 10080)
        try expectEqual(result.primary?.isExpired, false)
        try expectNil(result.secondary)
        try expectEqual(result.accountEmail, "test@example.invalid")
        try expectEqual(try Data(contentsOf: auth), fixture)
    }

    func testConfiguredHomeNeverFallsBackToAnotherAccount() throws {
        let selected = CodexCredentialStore.homeURL(environment: ["CODEX_HOME": "~/selected-codex"], userHome: directory)
        try expectEqual(selected, directory.appendingPathComponent("selected-codex"))
        try fixture.write(to: directory.appendingPathComponent("auth.json"))
        try expectThrows(try CodexCredentialStore(home: selected).read()) {
            try expectEqual($0 as? CodexQuotaError, .noCredential)
        }
    }

    func testKeyringModeUsesExistingKeychainAccountAndIgnoresOldFile() throws {
        try "cli_auth_credentials_store = 'keyring'\n".write(to: directory.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        try Data(#"{"tokens":{"access_token":"old-account"}}"#.utf8).write(to: directory.appendingPathComponent("auth.json"))
        let store = CodexCredentialStore(home: directory, readKeychain: { account in
            try expectEqual(account, CodexCredentialStore.keychainAccount(home: self.directory))
            return self.fixture
        })
        try expectEqual(try store.read().accessToken, "test-token")
        let absent = CodexCredentialStore(home: directory, readKeychain: { _ in nil })
        try expectThrows(try absent.read()) { try expectEqual($0 as? CodexQuotaError, .noCredential) }
    }

    func testAutoStoreFallsBackToFileAndIgnoresProfileSettings() throws {
        try fixture.write(to: directory.appendingPathComponent("auth.json"))
        try "cli_auth_credentials_store = \"auto\" # comment\n[profiles.other]\ncli_auth_credentials_store = \"ephemeral\"\n".write(to: directory.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        let store = CodexCredentialStore(home: directory, readKeychain: { _ in nil })
        try expectEqual(try store.read().accountID, "test-workspace")
    }

    func testAPIKeyDoesNotUseLeftoverChatGPTTokens() throws {
        for json in [#"{"auth_mode":"apikey","tokens":{"access_token":"old"}}"#,
                     #"{"OPENAI_API_KEY":"test-key","tokens":{"access_token":"old"}}"#] {
            try expectThrows(try CodexCredentialStore.parse(Data(json.utf8))) {
                try expectEqual($0 as? CodexQuotaError, .unsupportedAuthentication)
            }
        }
    }

    func testUnauthorizedNeverRefreshesOrChangesCredential() throws {
        let auth = directory.appendingPathComponent("auth.json")
        try fixture.write(to: auth)
        var count = 0
        var client = CodexQuotaClient(credentials: CodexCredentialStore(home: directory))
        client.send = { _ in count += 1; return (Data(), 401) }
        try expectThrows(try client.fetch()) { try expectEqual($0 as? CodexQuotaError, .http(401)) }
        try expectEqual(count, 1)
        try expectEqual(try Data(contentsOf: auth), fixture)
    }

    func testUnknownQuotaIsNotReportedAsFullAndExpiryIsPreserved() throws {
        for json in [#"{}"#, #"{"rate_limit":null}"#,
                     #"{"rate_limit":{"primary_window":{"used_percent":true}}}"#,
                     #"{"rate_limit":{"primary_window":{"used_percent":-1}}}"#] {
            try expectThrows(try CodexQuotaClient.parse(Data(json.utf8), now: Date()))
        }
        let expired = try CodexQuotaClient.parse(quota, now: Date(timeIntervalSince1970: 2_000_000_001))
        try expectEqual(expired.primary?.isExpired, true)
    }

    func testCustomBackendNeverReceivesStoredCredentials() throws {
        try fixture.write(to: directory.appendingPathComponent("auth.json"))
        try "chatgpt_base_url = 'https://example.invalid'".write(to: directory.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        var client = CodexQuotaClient(credentials: CodexCredentialStore(home: directory))
        client.send = { _ in throw TestFailure(message: "Must not send credentials") }
        try expectThrows(try client.fetch()) { try expectEqual($0 as? CodexQuotaError, .unsupportedConfiguration) }
    }

    func testAppServerTimeoutKillsStalledProcess() throws {
        let executable = directory.appendingPathComponent("codex")
        try """
        #!/bin/sh
        trap '' TERM
        printf '%s' "$$" > "$CODEX_INSTALL_DIR/pid"
        while IFS= read -r line; do :; done
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let client = CodexLiveUsageClient(environment: ["CODEX_INSTALL_DIR": directory.path])
        let start = ProcessInfo.processInfo.systemUptime
        try expectNil(client.fetch(timeout: 0.5))
        guard ProcessInfo.processInfo.systemUptime - start < 3 else {
            throw TestFailure(message: "Stalled CLI blocked past its deadline")
        }
        let pidText = try String(contentsOf: directory.appendingPathComponent("pid"), encoding: .utf8)
        guard let pid = Int32(pidText) else { throw TestFailure(message: "Missing fixture PID") }
        for _ in 0..<100 {
            if kill(pid, 0) != 0, errno == ESRCH { return }
            Thread.sleep(forTimeInterval: 0.01)
        }
        throw TestFailure(message: "Stalled CLI process was not cleaned up")
    }

    func testRetainedQuotaDiscardsExpiredWindows() throws {
        let date = Date()
        var previous = ProviderUsage(kind: .codex)
        previous.rateLimitCapturedAt = date.addingTimeInterval(-16 * 60)
        previous.primaryLimit = RateWindow(usedPercent: 60, resetsAt: date)
        previous.secondaryLimit = RateWindow(usedPercent: 20, resetsAt: date.addingTimeInterval(60))
        var current = ProviderUsage(kind: .codex)
        try expectEqual(current.retainCodexQuota(from: previous, at: date, reason: "offline"), true)
        try expectNil(current.primaryLimit)
        try expectEqual(current.secondaryLimit?.remainingPercent, 80)

        previous.secondaryLimit?.resetsAt = nil
        current = ProviderUsage(kind: .codex)
        try expectEqual(current.retainCodexQuota(from: previous, at: date, reason: "offline"), false)
        try expectNil(current.secondaryLimit)
    }

    func testAntigravityQuotaGroupsAndDisplayMode() throws {
        let payload = Data("""
        {"response":{"groups":[
            {"displayName":"Gemini Models","buckets":[
                {"bucketId":"gemini-weekly","window":"weekly","remainingFraction":0.25,"resetTime":"2027-01-02T00:00:00.125Z"},
                {"bucketId":"gemini-5h","window":"5h","remainingFraction":0,"resetTime":"2026-12-31T23:00:00Z"},
                {"bucketId":"gemini-disabled","remainingFraction":0,"disabled":true},
                {"bucketId":"gemini-unknown","remainingFraction":true}
            ]},
            {"displayName":"Claude and GPT models","buckets":[
                {"bucketId":"3p-weekly","window":"weekly","remaining":{"remainingFraction":0.5}},
                {"bucketId":"3p-5h","window":"5h"}
            ]}
        ]}}
        """.utf8)
        let now = Date(timeIntervalSince1970: 1_798_761_600)
        var snapshot = UsageSnapshot()
        var usage = ProviderUsage(kind: .antigravity)
        usage.scopedLimits = AntigravityUsage.parse(payload, now: now)
        snapshot.antigravityAccounts = [usage]
        let limits = usage.scopedLimits
        try expectEqual(limits.map(\.label), ["Gemini · 5 小時", "Gemini · 一週", "Claude + GPT · 一週"])
        try expectEqual(limits.map { $0.window.remainingPercent }, [0, 25, 50])
        try expectEqual(limits.map { $0.window.isExpired }, [true, false, false])
        try expectEqual(usage.antigravityRemaining(at: now), 25)
        try expectEqual(snapshot.orderedProviders(customOrder: [], mode: .antigravity).map(\.kind), [.antigravity])
        try expectEqual(snapshot.orderedProviders(customOrder: ["antigravity"], mode: .all).map(\.kind),
                        [.antigravity, .codex, .claude])
    }

    func testAntigravityKeepsAccountsSeparateAfterSwitching() throws {
        var collector = try antigravityFixture()
        var email = "Personal@example.invalid"
        var fraction = 0.75
        collector.send = { request in
            if request.url?.lastPathComponent == "GetUserStatus" {
                return (try JSONSerialization.data(withJSONObject: ["userStatus": ["email": email]]), 200)
            }
            return (self.antigravityQuota(fraction), 200)
        }
        var accounts = collector.collect()
        try expectEqual(accounts.map(\.accountName), ["Personal@example.invalid"])
        try expectEqual(accounts.map { $0.antigravityRemaining() }, [75])

        email = "work@example.invalid"
        fraction = 0.5
        accounts = collector.collect()
        try expectEqual(accounts.map(\.accountName), ["work@example.invalid", "Personal@example.invalid"])
        try expectEqual(accounts.map { $0.antigravityRemaining() }, [50, 75])
        try expectEqual(accounts.map(\.isAntigravityLive), [true, false])

        email = "PERSONAL@EXAMPLE.INVALID"
        fraction = 0.25
        accounts = collector.collect()
        try expectEqual(accounts.map(\.orderKey), ["antigravity:personal@example.invalid", "antigravity:work@example.invalid"])
        try expectEqual(accounts.map { $0.antigravityRemaining() }, [25, 50])

        collector.isServer = { _ in false }
        accounts = collector.collect()
        try expectEqual(accounts.map(\.isAntigravityLive), [false, false])
        try expectEqual(accounts.map { $0.antigravityRemaining() }, [25, 50])
    }

    func testAntigravityDiscardsAmbiguousAndExpiredQuota() throws {
        let fileManager = FixtureFileManager(home: directory)
        let cache = AntigravityAccountCache(fileManager: fileManager)
        let now = Date()
        let yesterday = now.addingTimeInterval(-24 * 60 * 60)
        _ = try cache.record([AntigravityAccountReading(
            email: "work@example.invalid", capturedAt: yesterday, limits: [
                ScopedLimit(label: "5h", window: RateWindow(usedPercent: 40, resetsAt: yesterday)),
                ScopedLimit(label: "weekly", window: RateWindow(usedPercent: 60))
            ]
        )])

        var collector = try antigravityFixture()
        var statusCalls = 0
        collector.send = { request in
            if request.url?.lastPathComponent == "GetUserStatus" {
                statusCalls += 1
                let email = statusCalls == 1 ? "work@example.invalid" : "other@example.invalid"
                return (try JSONSerialization.data(withJSONObject: ["userStatus": ["email": email]]), 200)
            }
            return (self.antigravityQuota(1), 200)
        }
        let accounts = collector.collect()
        try expectEqual(accounts.map(\.accountName), ["work@example.invalid"])
        try expectEqual(accounts.first?.scopedLimits.map { $0.window.isExpired }, [true, true])
        try expectNil(accounts.first?.antigravityRemaining())
        try expectEqual(cache.load().map(\.email), ["work@example.invalid"])
    }

    func testAntigravityCLIAddsAccountAndSharesTheDesktopCard() throws {
        let payload = Data(#"""
        {
          "product":"antigravity",
          "email":"Work@example.invalid",
          "conversation_title":"should not be stored",
          "quota":{
            "gemini-weekly":{"remaining_fraction":0.25,"reset_in_seconds":86400},
            "3p-5h":{"remaining_fraction":0.5,"reset_in_seconds":7200},
            "disabled-5h":{"remaining_fraction":0,"disabled":true},
            "credits":{"remaining_amount":100}
          }
        }
        """#.utf8)
        let fileManager = FixtureFileManager(home: directory)
        let now = Date()
        try expectEqual(try AntigravityCLI.capture(payload, now: now, fileManager: fileManager), true)
        let cache = AntigravityAccountCache(fileManager: fileManager)
        let entries = cache.load()
        try expectEqual(entries.map(\.email), ["Work@example.invalid"])
        try expectEqual(entries.first?.quotaSource, .cli)
        try expectEqual(entries.first?.limits.map(\.label), ["Gemini · 一週", "Claude + GPT · 5 小時"])
        try expectEqual(entries.first?.limits.first?.window.resetsAt, now.addingTimeInterval(86400))
        let cacheFile = directory.appendingPathComponent(".ai-usage/antigravity/accounts.json")
        let contents = try String(contentsOf: cacheFile, encoding: .utf8)
        try expectEqual(contents.contains("should not be stored"), false)

        let missingEmail = Data(#"{"product":"antigravity","quota":{}}"#.utf8)
        try expectEqual(try AntigravityCLI.capture(missingEmail, fileManager: fileManager), false)
        let collector = AntigravityUsage(fileManager: fileManager)
        try expectEqual(collector.collect().map(\.antigravitySource), [.cli])
        try expectEqual(collector.collect().first?.antigravityRemaining(), 25)

        var desktop = try antigravityFixture()
        desktop.send = { request in
            if request.url?.lastPathComponent == "GetUserStatus" {
                return (Data(#"{"userStatus":{"email":"work@example.invalid"}}"#.utf8), 200)
            }
            return (self.antigravityQuota(0.75), 200)
        }
        let accounts = desktop.collect()
        try expectEqual(accounts.count, 1)
        try expectEqual(accounts.first?.antigravitySource, .desktop)
        try expectEqual(accounts.first?.antigravityRemaining(), 75)
        try expectEqual(accounts.first?.antigravityCLIReading, entries.first)
        try expectEqual(accounts.first?.antigravityDesktopReading?.quotaSource, .desktop)
        try expectEqual(cache.load().count, 2)
    }

    func testAntigravityRemovalClearsLegacyAndCurrentCLIReadings() throws {
        let fileManager = FixtureFileManager(home: directory)
        let cache = AntigravityAccountCache(fileManager: fileManager)
        let now = Date()
        let limits = [ScopedLimit(label: "Gemini · 一週", window: RateWindow(usedPercent: 20))]
        let desktop = AntigravityAccountReading(email: "work@example.invalid", capturedAt: now, limits: limits)
        let cli = AntigravityAccountReading(email: "Work@example.invalid", capturedAt: now, limits: limits, source: .cli)
        let legacy = AntigravityAccountReading(email: "work@example.invalid", capturedAt: now, limits: limits, source: .cliImport)
        let other = AntigravityAccountReading(email: "personal@example.invalid", capturedAt: now, limits: limits, source: .cliImport)
        let readings = [desktop, cli, legacy, other]
        _ = try cache.record(readings)

        try cache.removeCLIAccount("WORK@example.invalid", now: now.addingTimeInterval(1))
        let file = directory.appendingPathComponent(".ai-usage/antigravity/accounts.json")
        let remaining = [other, desktop]
        try expectEqual(try JSONDecoder().decode([AntigravityAccountReading].self, from: Data(contentsOf: file)), remaining)
        try expectEqual(cache.load(), remaining)

        // An older collector may still write snapshots without checking removals.
        try JSONEncoder().encode(readings).write(to: file, options: .atomic)
        try expectEqual(cache.load(), [desktop, other])
        _ = try cache.record([cli], enrollmentStartedAt: now)
        try expectEqual(cache.load(), remaining)
        let refreshedCLI = AntigravityAccountReading(email: cli.email, capturedAt: now.addingTimeInterval(3),
                                                     limits: limits, source: .cli)
        _ = try cache.record([refreshedCLI], enrollmentStartedAt: now.addingTimeInterval(2))
        try expectEqual(cache.load(), [refreshedCLI, other, desktop])
    }

    func testAntigravityCLIStatusLinePreservesExistingOutputAndCanBeReinstalled() throws {
        let settings = directory.appendingPathComponent("settings.json")
        let capture = directory.appendingPathComponent("capture ' test")
        let captured = directory.appendingPathComponent("captured.json")
        try """
        #!/bin/sh
        [ "$1" = --capture-antigravity-statusline ] && /bin/cat > "$AIBAR_TEST_OUTPUT"
        """.write(to: capture, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: capture.path)
        try JSONSerialization.data(withJSONObject: [
            "model": "untouched",
            "statusLine": ["command": #"IFS= read -r payload; printf 'legacy:%s\n' "$payload""#, "padding": 2]
        ]).write(to: settings)

        try AntigravityCLI.installStatusLine(in: settings, executable: capture)
        let configured = try Data(contentsOf: settings)
        try AntigravityCLI.installStatusLine(in: settings, executable: capture)
        try expectEqual(try Data(contentsOf: settings), configured)
        let config = try JSONSerialization.jsonObject(with: configured) as? [String: Any]
        let statusLine = config?["statusLine"] as? [String: Any]
        try expectEqual(config?["model"] as? String, "untouched")
        try expectEqual(statusLine?["padding"] as? Int, 2)
        guard let command = statusLine?["command"] as? String else { throw TestFailure(message: "Missing CLI status command") }

        let payload = directory.appendingPathComponent("payload.json")
        let input = Data("{\"product\":\"antigravity\"}\n".utf8)
        try input.write(to: payload)
        let fixture = Process()
        fixture.executableURL = URL(fileURLWithPath: "/bin/sh")
        fixture.arguments = ["-c", command]
        fixture.environment = ["AIBAR_TEST_OUTPUT": captured.path]
        fixture.standardInput = try FileHandle(forReadingFrom: payload)
        let output = Pipe()
        fixture.standardOutput = output
        try fixture.run()
        fixture.waitUntilExit()
        try expectEqual(fixture.terminationStatus, 0)
        try expectEqual(output.fileHandleForReading.readDataToEndOfFile(), Data("legacy:".utf8) + input)
        try expectEqual(try Data(contentsOf: captured), input)
    }

    func testAntigravityCLISetupReportsTheAccountFromItsOwnSession() throws {
        let fileManager = FixtureFileManager(home: directory)
        let first = AntigravityCLISetup(id: UUID(), fileManager: fileManager)
        let second = AntigravityCLISetup(id: UUID(), fileManager: fileManager)
        let executable = URL(fileURLWithPath: "/example/AIBar")
        _ = try first.prepare(executable: executable)
        _ = try second.prepare(executable: executable)

        let payload = Data(#"{"product":"antigravity","email":"work@example.invalid","quota":{"gemini-weekly":{"remaining_fraction":0.5}}}"#.utf8)
        let accountOnly = Data(#"{"product":"antigravity","email":"personal@example.invalid"}"#.utf8)
        try AntigravityCLI.capture(payload, fileManager: fileManager)
        try expectNil(first.receipt())
        try expectNil(second.receipt())

        try AntigravityCLI.capture(payload, fileManager: fileManager, setupID: first.id)
        try expectEqual(first.receipt(), AntigravityCLISetupReceipt(result: .reported, email: "work@example.invalid", hasQuota: true))
        try expectNil(second.receipt())

        try AntigravityCLI.capture(Data(#"{"product":"antigravity"}"#.utf8), fileManager: fileManager, setupID: second.id)
        try expectEqual(second.receipt()?.result, .waitingForIdentity)
        try AntigravityCLI.capture(Data("invalid statusline".utf8), fileManager: fileManager, setupID: second.id)
        try expectEqual(second.receipt()?.result, .captureFailed)

        try AntigravityCLI.capture(accountOnly, fileManager: fileManager, setupID: second.id)
        try expectEqual(second.receipt(), AntigravityCLISetupReceipt(result: .reported, email: "personal@example.invalid", hasQuota: false))
        first.discard()
        try AntigravityCLI.capture(payload, fileManager: fileManager, setupID: first.id)
        try expectNil(first.receipt())
    }

    func testAntigravityCLISetupLaunchesAGYAfterConfiguring() throws {
        let setup = AntigravityCLISetup(id: UUID(), fileManager: FixtureFileManager(home: directory))
        let aibar = directory.appendingPathComponent("Fake AIBar's binary")
        let agy = directory.appendingPathComponent("agy")
        let order = directory.appendingPathComponent("order")
        try """
        #!/bin/sh
        [ "$1" = --add-antigravity-account ] || exit 1
        printf 'configure\\n' >> "$AIBAR_TEST_ORDER"
        """.write(to: aibar, atomically: true, encoding: .utf8)
        try """
        #!/bin/sh
        if [ "$1" = --help ]; then
            printf '  --settings  Settings for this session\\n'
            exit 0
        fi
        [ "$1" = --settings ] && [ -f "$2" ] || exit 1
        [ "$AIBAR_ANTIGRAVITY_SETUP_ID" = "$AIBAR_EXPECTED_ID" ] || exit 1
        printf 'launch\\n' >> "$AIBAR_TEST_ORDER"
        printf '%s\\n' '{"result":"reported","email":"cli@example.invalid","hasQuota":false}' > "${2%/*}/receipt.json"
        """.write(to: agy, atomically: true, encoding: .utf8)
        for executable in [aibar, agy] {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }

        let launcher = try setup.prepare(executable: aibar, requiresTerminal: false)
        try expectEqual(setup.sessionHasEnded, false)
        let statusLine = try AntigravityCLI.installStatusLine(
            in: directory.appendingPathComponent("settings.json"), executable: aibar)
        try setup.writeSettingsOverride(statusLine: statusLine)
        let config = launcher.deletingLastPathComponent().appendingPathComponent("settings-override.json")
        let settings = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any]
        let options = settings?["statusLine"] as? [String: Any]
        let hook = options?["command"] as? String
        try expectEqual(hook?.hasPrefix("export AIBAR_ANTIGRAVITY_SETUP_ID=\(setup.id.uuidString); "), true)
        try expectEqual((statusLine["command"] as? String)?.contains(setup.id.uuidString), false)
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
        shell.arguments = ["-f", launcher.path]
        shell.environment = [
            "PATH": directory.path + ":/usr/bin:/bin",
            "HOME": directory.path,
            "AIBAR_EXPECTED_ID": setup.id.uuidString,
            "AIBAR_TEST_ORDER": order.path
        ]
        shell.standardOutput = FileHandle.nullDevice
        try shell.run()
        shell.waitUntilExit()
        try expectEqual(shell.terminationStatus, 0)
        try expectEqual(try String(contentsOf: order, encoding: .utf8), "configure\nlaunch\n")
        try expectEqual(setup.sessionHasEnded, true)
        try expectEqual(setup.receipt(), AntigravityCLISetupReceipt(
            result: .reported, email: "cli@example.invalid", hasQuota: false
        ))
    }

    func testAntigravityIsolatedLauncherKeepsTheHostLoginEnvironmentSeparate() throws {
        let setup = AntigravityCLISetup(id: UUID(), fileManager: FixtureFileManager(home: directory))
        let aibar = directory.appendingPathComponent("fake-aibar")
        let agy = directory.appendingPathComponent("agy")
        let callback = directory.appendingPathComponent("callback")
        let host = AntigravityCLI.shellQuote(directory.path)
        let isolatedHome = AntigravityCLI.shellQuote(setup.isolatedHome.path)
        try """
        #!/bin/sh
        [ "$HOME" = \(host) ] && [ "$AIBAR_ANTIGRAVITY_SETUP_ID" = '\(setup.id.uuidString)' ] || exit 1
        if [ "$1" = --capture-antigravity-statusline ]; then
            /bin/cat > \(AntigravityCLI.shellQuote(callback.path))
        else
            [ "$1" = --add-antigravity-account ]
        fi
        """.write(to: aibar, atomically: true, encoding: .utf8)
        try """
        #!/bin/sh
        [ "$HOME" = \(isolatedHome) ] && [ "$AGY_CLI_FORCE_FILE_TOKEN_STORAGE" = 1 ] || exit 1
        [ -z "$GEMINI_API_KEY" ] || exit 1
        if [ "$1" = --help ]; then
            printf '  --settings  Settings for this session\\n'
            exit 0
        fi
        [ "$PWD" -ef \(isolatedHome) ] && [ "$1" = --settings ] || exit 1
        command=$(/usr/bin/plutil -extract statusLine.command raw -o - "$2") || exit 1
        printf '%s\\n' '{"product":"antigravity","email":"cli@example.invalid"}' | /bin/sh -c "$command"
        """.write(to: agy, atomically: true, encoding: .utf8)
        for script in [aibar, agy] {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        }
        let launcher = try setup.prepare(executable: aibar, requiresTerminal: false, isolated: true)
        let statusLine = try AntigravityCLI.installStatusLine(in: setup.isolatedStatusLineSettings, executable: aibar)
        try setup.writeSettingsOverride(statusLine: statusLine)

        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
        shell.arguments = ["-f", launcher.path]
        shell.environment = ["HOME": directory.path, "PATH": directory.path + ":/usr/bin:/bin",
                             "GEMINI_API_KEY": "test-only"]
        shell.standardOutput = FileHandle.nullDevice
        try shell.run()
        shell.waitUntilExit()
        guard shell.terminationStatus == 0 else {
            throw TestFailure(message: "Isolated launcher exited with \(shell.terminationStatus)")
        }
        try expectEqual(setup.sessionHasEnded, true)
        try expectEqual(setup.isolatedProfile()?.executable.path, agy.path)
        try expectEqual(try String(contentsOf: callback, encoding: .utf8),
                        "{\"product\":\"antigravity\",\"email\":\"cli@example.invalid\"}\n")
    }

    func testAntigravityCLICollectorSurvivesAppMove() throws {
        let fileManager = FixtureFileManager(home: directory)
        let bundle = directory.appendingPathComponent("Original AIBar.app")
        let app = bundle.appendingPathComponent("Contents/MacOS/AIBar")
        let plist = bundle.appendingPathComponent("Contents/Info.plist")
        let contents = Data("fixture CLI collector".utf8)
        try fileManager.createDirectory(at: app.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("bundle metadata".utf8).write(to: plist)
        try contents.write(to: app)
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: app.path)
        let collector = try AntigravityCLI.installCollector(from: app, fileManager: fileManager)
        try expectEqual(try Data(contentsOf: collector), contents)
        try expectEqual(fileManager.isExecutableFile(atPath: collector.path), true)

        let movedBundle = directory.appendingPathComponent("Moved AIBar.app")
        try fileManager.moveItem(at: bundle, to: movedBundle)
        let moved = movedBundle.appendingPathComponent("Contents/MacOS/AIBar")
        try expectEqual(try Data(contentsOf: collector), contents)
        let installedPlist = collector.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist")
        try expectEqual(try Data(contentsOf: installedPlist), Data("bundle metadata".utf8))
        let update = Data("updated CLI collector".utf8)
        try update.write(to: moved)
        try expectEqual(try AntigravityCLI.installCollector(from: moved, fileManager: fileManager), collector)
        try expectEqual(try Data(contentsOf: collector), update)
    }

    func testAntigravityReadsNativeCLIQuotaAndRequiresMissingIdentity() throws {
        let executable = directory.appendingPathComponent("fake-agy")
        let reset = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
        let report = """
        {"groups":[{"name":"Gemini Models","buckets":[
            {"id":"gemini-5h","window":"5h","remaining_fraction":0.51,"reset_time":"\(reset)"},
            {"id":"3p-weekly","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}
        ]}]}
        """
        try """
        #!/bin/sh
        [ "$#" = 2 ] && [ "$1" = usage ] && [ "$2" = --json ] || exit 1
        /bin/cat <<'JSON'
        \(report)
        JSON
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let fileManager = FixtureFileManager(home: directory)
        let result = try AntigravityCLIQuota.read(executable: executable, fileManager: fileManager, isBusy: { false })
        try expectNil(result.email)
        try expectEqual(result.limits.map(\.label), ["Gemini · 5 小時", "Gemini · 一週", "Claude + GPT · 5 小時", "Claude + GPT · 一週"])
        try expectEqual(result.limits.first?.window.remainingPercent?.rounded(), 51)
        try expectNil(result.limits[2].window.remainingPercent)
        try expectEqual(result.limits[3].window.remainingPercent, 100)
        try expectNil(result.limits[3].window.resetsAt)
        try expectThrows(try result.record(fileManager: fileManager))
        let confirmation = try AntigravityCLISetupPhase.afterReading(result, fileManager: fileManager)
        try expectEqual(confirmation.isBusy, false)
        try expectEqual(confirmation.pendingQuota?.limits, result.limits)
        try expectNil(confirmation.receipt)
        try expectEqual(AntigravityAccountCache(fileManager: fileManager).load().count, 0)
        let finished = try AntigravityCLISetupPhase.afterReading(
            result, confirmedEmail: "person@example.invalid", fileManager: fileManager
        )
        try expectEqual(finished.isBusy, false)
        try expectNil(finished.pendingQuota)
        try expectEqual(finished.receipt, AntigravityCLISetupReceipt(
            result: .reported, email: "person@example.invalid", hasQuota: true
        ))
        let saved = AntigravityAccountCache(fileManager: fileManager).load()
        try expectEqual(saved.map(\.email), ["person@example.invalid"])
        try expectEqual(saved.map(\.quotaSource), [.cli])
        let authenticatedReport = """
        {"status":"SUCCESS","num_turns":0,"email":"native@example.invalid","command":{"name":"usage","data":\(report)}}
        """
        let authenticated = try AntigravityCLIQuota.parse(Data(authenticatedReport.utf8))
        try expectEqual(authenticated.email, "native@example.invalid")
        let verified = try authenticated.record(for: "different@example.invalid", fileManager: fileManager)
        try expectEqual(verified.email, "native@example.invalid")
        try expectThrows(try AntigravityCLIQuota.read(executable: executable, fileManager: fileManager, isBusy: { true })) {
            try expectEqual($0 as? AntigravityCLIQuota.Failure, .activeCLI)
        }
    }

    func testAntigravityCLISetupInstallsOnlyOnRequestAndContinues() throws {
        let setup = AntigravityCLISetup(id: UUID(), fileManager: FixtureFileManager(home: directory))
        let executable = directory.appendingPathComponent("fake-aibar")
        let bootstrap = directory.appendingPathComponent("official-installer")
        let downloader = directory.appendingPathComponent("fake-curl")
        let launchLog = directory.appendingPathComponent("launch-log")
        let downloadLog = directory.appendingPathComponent("download-log")
        let installedAGY = directory.appendingPathComponent(".local/bin/agy")

        try """
        #!/bin/sh
        [ "$1" = --add-antigravity-account ] || exit 1
        printf 'configure\\n' >> "$AIBAR_TEST_ORDER"
        """.write(to: executable, atomically: true, encoding: .utf8)
        try """
        #!/bin/sh
        set -e
        mkdir -p "$HOME/.local/bin"
        printf 'installer profile change\\n' > "$HOME/.bashrc"
        cat > "$HOME/.local/bin/agy" <<'AGY'
        #!/bin/sh
        if [ "${1:-}" = --version ]; then
            printf '1.5.22\\n'
            exit 0
        fi
        [ "$AIBAR_ANTIGRAVITY_SETUP_ID" = "$AIBAR_EXPECTED_ID" ] || exit 1
        printf 'launch\\n' >> "$AIBAR_TEST_ORDER"
        AGY
        chmod 700 "$HOME/.local/bin/agy"
        """.write(to: bootstrap, atomically: true, encoding: .utf8)
        try """
        #!/bin/sh
        set -e
        printf 'download\\n' >> "$AIBAR_TEST_DOWNLOAD"
        while [ "$#" -gt 0 ]; do
            if [ "$1" = -o ]; then
                /bin/cp "$AIBAR_TEST_BOOTSTRAP" "$2"
                exit 0
            fi
            shift
        done
        exit 1
        """.write(to: downloader, atomically: true, encoding: .utf8)
        for script in [executable, downloader] {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        }

        func run(install: Bool, downloadCommand: URL) throws -> Int32 {
            let launcher = try setup.prepare(executable: executable, installIfMissing: install,
                                             downloader: downloadCommand, systemBinPaths: [], requiresTerminal: false)
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
            shell.arguments = ["-f", launcher.path]
            shell.environment = [
                "PATH": "/usr/bin:/bin",
                "HOME": directory.path,
                "AIBAR_EXPECTED_ID": setup.id.uuidString,
                "AIBAR_TEST_ORDER": launchLog.path,
                "AIBAR_TEST_BOOTSTRAP": bootstrap.path,
                "AIBAR_TEST_DOWNLOAD": downloadLog.path
            ]
            shell.standardOutput = FileHandle.nullDevice
            shell.standardError = FileHandle.nullDevice
            try shell.run()
            shell.waitUntilExit()
            return shell.terminationStatus
        }

        try expectEqual(try run(install: false, downloadCommand: downloader), 1)
        try expectEqual(setup.receipt()?.result, .missingCLI)
        try expectEqual(FileManager.default.fileExists(atPath: downloadLog.path), false)
        try expectEqual(try run(install: true, downloadCommand: URL(fileURLWithPath: "/usr/bin/false")), 1)
        try expectEqual(setup.receipt()?.result, .installationFailed)
        try expectEqual(FileManager.default.fileExists(atPath: launchLog.path), false)

        try expectEqual(try run(install: true, downloadCommand: downloader), 0)
        try expectEqual(setup.sessionHasEnded, true)
        try expectEqual(setup.receipt()?.result, .waitingForReport)
        try expectEqual(try String(contentsOf: launchLog, encoding: .utf8), "configure\nlaunch\n")
        try expectEqual(FileManager.default.isExecutableFile(atPath: installedAGY.path), true)
        try expectEqual(FileManager.default.fileExists(atPath: directory.appendingPathComponent(".bashrc").path), false)
        try expectEqual(try FileManager.default.contentsOfDirectory(atPath: installedAGY.deletingLastPathComponent().path), ["agy"])

        try expectEqual(try run(install: true, downloadCommand: downloader), 0)
        try expectEqual(try String(contentsOf: downloadLog, encoding: .utf8), "download\n")
    }

    private func antigravityFixture() throws -> AntigravityUsage {
        let daemon = directory.appendingPathComponent(".gemini/antigravity/daemon")
        try FileManager.default.createDirectory(at: daemon, withIntermediateDirectories: true)
        let hub = Data(#"{"pid":123,"httpPort":61275,"csrfToken":"fixture"}"#.utf8)
        try hub.write(to: daemon.appendingPathComponent("hub_61275.json"))
        return AntigravityUsage(fileManager: FixtureFileManager(home: directory), isServer: { $0 == 123 })
    }

    private func antigravityQuota(_ fraction: Double) -> Data {
        let reset = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3_600))
        return Data("""
        {"response":{"groups":[{"buckets":[{"bucketId":"gemini-5h","remainingFraction":\(fraction),"resetTime":"\(reset)"}]}]}}
        """.utf8)
    }

    @MainActor
    func testAntigravityRefreshUpdatesMenuBar() async throws {
        let suiteName = "AIBarTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw TestFailure(message: "Could not create test preferences")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = DisplayPreferences(defaults: defaults)
        preferences.mode = .antigravity
        let cache = AntigravityAccountCache(fileManager: FixtureFileManager(home: directory))
        let oldCLI = AntigravityAccountReading(email: "personal@example.invalid", capturedAt: Date(),
                                               limits: [], source: .cliImport)
        _ = try cache.record([oldCLI])
        let store = UsageStore(
            preferences: preferences,
            collectCodex: { _ in (ProviderUsage(kind: .codex), false) },
            collectClaude: { UsageSnapshot() },
            collectAntigravity: {
                var usage = ProviderUsage(kind: .antigravity, accountName: "work@example.invalid")
                usage.scopedLimits = [
                    ScopedLimit(label: "Gemini · 5 小時", window: RateWindow(usedPercent: 20)),
                    ScopedLimit(label: "Gemini · 一週", window: RateWindow(usedPercent: 75))
                ]
                return [usage, oldCLI.usage(isLive: false, now: Date())]
            }
        )
        await store.refresh()
        for _ in 0..<40 {
            if !store.isRefreshing { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        try expectEqual(store.isRefreshing, false)
        try expectEqual(store.menuBarLines.map(\.code), ["AG1", "AG2"])
        try expectEqual(store.menuBarLines.map(\.value), ["25%", "--"])
        preferences.setAntigravityAccount("antigravity:work@example.invalid", visible: false)
        try expectEqual(store.visibleProviders.map(\.accountName), ["personal@example.invalid"])
        try expectEqual(DisplayPreferences(defaults: defaults).hiddenAntigravityAccounts, ["antigravity:work@example.invalid"])
        preferences.setAntigravityAccount("antigravity:work@example.invalid", visible: true)
        try expectEqual(store.menuBarLines.map(\.value), ["25%", "--"])
        preferences.setAntigravityAccount("antigravity:personal@example.invalid", visible: false)
        try store.removeAntigravityCLIAccount("personal@example.invalid", cache: cache)
        try expectEqual(store.snapshot.antigravityAccounts.map(\.accountName), ["work@example.invalid"])
        try expectEqual(preferences.hiddenAntigravityAccounts.isEmpty, true)
        try expectEqual(cache.load(), [])
    }

    @MainActor
    func testAntigravityCLITimerRefreshesQuotaWithoutGuessingIdentity() async throws {
        let suiteName = "AIBarTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw TestFailure(message: "Could not create test preferences")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = DisplayPreferences(defaults: defaults)
        preferences.mode = .antigravity

        let fileManager = FixtureFileManager(home: directory)
        let cache = AntigravityAccountCache(fileManager: fileManager)
        let executable = directory.appendingPathComponent("agy")
        let report = directory.appendingPathComponent("report.json")
        try """
        #!/bin/sh
        [ "$#" = 2 ] && [ "$1" = usage ] && [ "$2" = --json ] || exit 1
        /bin/cat "$HOME/report.json"
        """.write(to: executable, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let reset = Date().addingTimeInterval(3600)
        let saved = AntigravityAccountReading(email: "work@example.invalid", capturedAt: Date(), limits: [
            ScopedLimit(label: "Gemini · 5 小時", window: RateWindow(usedPercent: 67, resetsAt: reset))
        ], source: .cli)
        _ = try cache.record([saved])

        func writeReport(remaining: Double, email: String? = nil) throws {
            let bucket: [String: Any] = [
                "id": "gemini-5h", "remaining_fraction": remaining,
                "reset_time": ISO8601DateFormatter().string(from: reset)
            ]
            var payload: [String: Any] = ["groups": [["buckets": [bucket]]]]
            if let email { payload["email"] = email }
            try JSONSerialization.data(withJSONObject: payload).write(to: report, options: .atomic)
        }

        try writeReport(remaining: 0.7)
        let store = UsageStore(
            preferences: preferences,
            refreshInterval: 0.2,
            collectCodex: { _ in (ProviderUsage(kind: .codex), false) },
            collectClaude: { UsageSnapshot() },
            collectAntigravity: {
                AntigravityUsage(fileManager: fileManager, readCLIQuota: {
                    try AntigravityCLIQuota.read(executable: executable, fileManager: fileManager, isBusy: { false })
                }).collect()
            }
        )

        func waitForMenuBar(_ values: [String]) async throws {
            for _ in 0..<160 {
                if store.menuBarLines.map(\.value) == values { return }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            try expectEqual(store.menuBarLines.map(\.value), values)
        }

        try await waitForMenuBar(["70%", "33%"])
        try expectEqual(store.menuBarLines.first?.code, "AG CLI")
        try expectEqual(store.snapshot.antigravityAccounts.filter(\.isAntigravityLive).map(\.orderKey),
                        ["antigravity:current-cli"])
        try writeReport(remaining: 0.45)
        try await waitForMenuBar(["45%", "33%"])
        try expectEqual(cache.load(), [saved])

        try writeReport(remaining: 0.61, email: "Work@example.invalid")
        try await waitForMenuBar(["61%"])
        try expectEqual(cache.load().map(\.key), ["work@example.invalid"])
        try expectEqual(store.snapshot.antigravityAccounts.first?.isAntigravityCLILive, true)
    }

    @MainActor
    func testAntigravityUpdatesEachLinkedCLIProfileWithItsOwnLogin() async throws {
        let suiteName = "AIBarTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw TestFailure(message: "Could not create test preferences")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = DisplayPreferences(defaults: defaults)
        preferences.mode = .antigravity
        let fileManager = FixtureFileManager(home: directory)
        let cache = AntigravityAccountCache(fileManager: fileManager)
        let executable = directory.appendingPathComponent("agy")
        try """
        #!/bin/sh
        [ "$AGY_CLI_FORCE_FILE_TOKEN_STORAGE" = 1 ] &&
        [ "$1" = --log-file ] && [ "$3" = usage ] && [ "$4" = --json ] || exit 1
        if [ ! -f "$HOME/no-isolation" ]; then
            printf '%s\\n' "Using file-based token storage because AGY_CLI_FORCE_FILE_TOKEN_STORAGE is set" > "$2"
        fi
        test -f "$HOME/report.json" || { printf '%s\\n' "Please sign in" >&2; exit 1; }
        /bin/cat "$HOME/report.json"
        """.write(to: executable, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let personal = AntigravityCLIProfile(id: UUID(), executable: executable)
        let work = AntigravityCLIProfile(id: UUID(), executable: executable)
        func home(_ profile: AntigravityCLIProfile) -> URL {
            AntigravityCLIProfile.home(for: profile.id, fileManager: fileManager)
        }
        for profile in [personal, work] {
            let login = home(profile).appendingPathComponent(".gemini/antigravity-cli/antigravity-oauth-token")
            try fileManager.createDirectory(at: login.deletingLastPathComponent(), withIntermediateDirectories: true)
            try AntigravityCLIQuota.verifyIsolation(profile, fileManager: fileManager)
            try expectThrows(try AntigravityCLIQuota.read(profile: profile, fileManager: fileManager)) {
                try expectEqual($0 as? AntigravityCLIQuota.Failure, .signInRequired)
            }
            try Data("test-only, not a credential".utf8).write(to: login)
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: login.path)
        }

        func writeReport(_ profile: AntigravityCLIProfile, _ fraction: Double, email: String? = nil) throws {
            let bucket: [String: Any] = ["id": "gemini-5h", "remaining_fraction": fraction]
            var payload: [String: Any] = ["groups": [["buckets": [bucket]]]]
            if let email { payload["email"] = email }
            try JSONSerialization.data(withJSONObject: payload).write(to: home(profile).appendingPathComponent("report.json"),
                                                                      options: .atomic)
        }
        try writeReport(personal, 0.80)
        try writeReport(work, 0.60)
        _ = try AntigravityCLIQuota.read(profile: personal, fileManager: fileManager)
            .record(for: "personal@example.invalid", profile: personal, fileManager: fileManager)
        _ = try AntigravityCLIQuota.read(profile: work, fileManager: fileManager)
            .record(for: "work@example.invalid", profile: work, fileManager: fileManager)
        let store = UsageStore(
            preferences: preferences,
            refreshInterval: 0.2,
            collectCodex: { _ in (ProviderUsage(kind: .codex), false) },
            collectClaude: { UsageSnapshot() },
            collectAntigravity: {
                AntigravityUsage(fileManager: fileManager, readCLIProfileQuota: {
                    try AntigravityCLIQuota.read(profile: $0, fileManager: fileManager)
                }).collect()
            }
        )
        func waitForMenuBar(_ values: [String]) async throws {
            for _ in 0..<160 {
                if store.menuBarLines.map(\.value) == values { return }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            try expectEqual(store.menuBarLines.map(\.value), values)
        }

        try await waitForMenuBar(["80%", "60%"])
        try writeReport(personal, 0.72)
        try writeReport(work, 0.54)
        try await waitForMenuBar(["72%", "54%"])
        try expectEqual(store.snapshot.antigravityAccounts.map(\.isAntigravityCLILive), [true, true])
        try expectEqual(store.snapshot.antigravityAccounts.map { $0.scopedLimits.count }, [4, 4])

        try writeReport(personal, 0.25, email: "work@example.invalid")
        try writeReport(work, 0.41)
        try await waitForMenuBar(["72%", "41%"])
        try expectEqual(store.snapshot.antigravityAccounts.map(\.isAntigravityCLILive), [false, true])
        try expectEqual(store.snapshot.antigravityAccounts.first?.antigravityCLISyncError,
                        AntigravityCLIQuota.Failure.accountMismatch.localizedDescription)
        try Data().write(to: home(personal).appendingPathComponent("no-isolation"))
        try expectThrows(try AntigravityCLIQuota.read(profile: personal, fileManager: fileManager)) {
            try expectEqual($0 as? AntigravityCLIQuota.Failure, .isolationUnavailable)
        }
        try expectEqual(cache.load().map(\.cliProfile), [personal, work])
    }

    @MainActor
    func testAutomaticRecoveryInSameStore() async throws {
        let fixture = try CodexRefreshFixture(directory: directory)
        let store = UsageStore(
            refreshInterval: 1.5,
            codexTimeout: 0.75,
            collectCodex: { fixture.collectCodex(previous: $0) },
            collectClaude: {
                _ = fixture.releaseClaude.wait(timeout: .now() + 20)
                return UsageSnapshot()
            },
            collectAntigravity: { [ProviderUsage(kind: .antigravity)] }
        )
        let initialRefresh = Task { await store.refresh() }
        defer {
            fixture.releaseClaude.signal()
            fixture.releaseCodex.signal()
        }

        try await waitForCodex(store, remaining: 86, note: "查詢即時額度")
        try await waitForCodex(store, remaining: 86, note: "上次有效額度")
        try await waitForCodex(store, remaining: 86, note: "查詢逾時")
        try await waitForCodex(store, remaining: 63, note: "查詢即時額度")
        fixture.releaseCodex.signal()
        let lateResultReturned = await Task.detached { fixture.waitForLateResult() }.value
        try expectEqual(lateResultReturned, true)
        try await Task.sleep(nanoseconds: 100_000_000)
        try expectEqual(store.snapshot.codex.primaryLimit?.remainingPercent, 63)
        fixture.releaseClaude.signal()
        await initialRefresh.value
        try expectEqual(store.snapshot.codex.primaryLimit?.remainingPercent, 63)
    }

    @MainActor
    private func waitForCodex(_ store: UsageStore, remaining: Double, note: String) async throws {
        for _ in 0..<240 {
            let usage = store.snapshot.codex
            if usage.primaryLimit?.remainingPercent == remaining, usage.note?.contains(note) == true { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw TestFailure(message: "Did not see \(remaining)% with note \(note)")
    }

}

// The real collector talks to an isolated app-server fixture. The held call
// simulates work that returns after the store's watchdog has moved on.
private final class CodexRefreshFixture: @unchecked Sendable {
    let releaseClaude = DispatchSemaphore(value: 0)
    let releaseCodex = DispatchSemaphore(value: 0)
    private let lateResultReturned = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var attempts = 0
    private let directory: URL

    init(directory: URL) throws {
        self.directory = directory
        let executable = directory.appendingPathComponent("codex")
        try """
        #!/bin/sh
        test "$FIXTURE_USED" != fail || exit 1
        printf '%s\\n' '{"id":2,"result":{"account":{"email":"fixture@example.invalid"}}}'
        printf '{"id":3,"result":{"rateLimits":{"primary":{"usedPercent":%s,"windowDurationMins":300}}}}\\n' "$FIXTURE_USED"
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    func waitForLateResult() -> Bool {
        lateResultReturned.wait(timeout: .now() + 3) == .success
    }

    func collectCodex(previous: ProviderUsage?) -> (usage: ProviderUsage, isLive: Bool) {
        lock.lock()
        attempts += 1
        let attempt = attempts
        lock.unlock()

        if attempt == 3 {
            _ = releaseCodex.wait(timeout: .now() + 20)
            var late = ProviderUsage(kind: .codex)
            late.rateLimitCapturedAt = Date()
            late.primaryLimit = RateWindow(usedPercent: 99)
            lateResultReturned.signal()
            return (late, true)
        }

        let used = attempt == 1 ? "14" : attempt == 2 ? "fail" : "37"
        let environment = [
            "CODEX_INSTALL_DIR": directory.path,
            "CODEX_HOME": directory.path,
            "FIXTURE_USED": used
        ]
        return UsageCollector(fileManager: FixtureFileManager(home: directory), environment: environment)
            .collectCodex(previousLive: previous)
    }
}

private final class FixtureFileManager: FileManager, @unchecked Sendable {
    private let home: URL

    init(home: URL) {
        self.home = home
        super.init()
    }

    override var homeDirectoryForCurrentUser: URL { home }
}

struct TestFailure: Error { let message: String }
func expectEqual<T: Equatable>(_ actual: @autoclosure () throws -> T, _ expected: T) throws {
    guard try actual() == expected else { throw TestFailure(message: "Expected values to match") }
}
func expectNil<T>(_ value: T?) throws {
    guard value == nil else { throw TestFailure(message: "Expected nil") }
}
func expectThrows<T>(_ operation: @autoclosure () throws -> T, check: (Error) throws -> Void = { _ in }) throws {
    do { _ = try operation() } catch { try check(error); return }
    throw TestFailure(message: "Expected operation to fail")
}

let checks: [(String, (CodexQuotaTests) throws -> Void)] = [
    ("testExistingLoginWorksWithoutCodexExecutableAndIsUnchanged", { try $0.testExistingLoginWorksWithoutCodexExecutableAndIsUnchanged() }),
    ("testConfiguredHomeNeverFallsBackToAnotherAccount", { try $0.testConfiguredHomeNeverFallsBackToAnotherAccount() }),
    ("testKeyringModeUsesExistingKeychainAccountAndIgnoresOldFile", { try $0.testKeyringModeUsesExistingKeychainAccountAndIgnoresOldFile() }),
    ("testAutoStoreFallsBackToFileAndIgnoresProfileSettings", { try $0.testAutoStoreFallsBackToFileAndIgnoresProfileSettings() }),
    ("testAPIKeyDoesNotUseLeftoverChatGPTTokens", { try $0.testAPIKeyDoesNotUseLeftoverChatGPTTokens() }),
    ("testUnauthorizedNeverRefreshesOrChangesCredential", { try $0.testUnauthorizedNeverRefreshesOrChangesCredential() }),
    ("testUnknownQuotaIsNotReportedAsFullAndExpiryIsPreserved", { try $0.testUnknownQuotaIsNotReportedAsFullAndExpiryIsPreserved() }),
    ("testCustomBackendNeverReceivesStoredCredentials", { try $0.testCustomBackendNeverReceivesStoredCredentials() }),
    ("testAppServerTimeoutKillsStalledProcess", { try $0.testAppServerTimeoutKillsStalledProcess() }),
    ("testRetainedQuotaDiscardsExpiredWindows", { try $0.testRetainedQuotaDiscardsExpiredWindows() }),
    ("testAntigravityQuotaGroupsAndDisplayMode", { try $0.testAntigravityQuotaGroupsAndDisplayMode() }),
    ("testAntigravityKeepsAccountsSeparateAfterSwitching", { try $0.testAntigravityKeepsAccountsSeparateAfterSwitching() }),
    ("testAntigravityDiscardsAmbiguousAndExpiredQuota", { try $0.testAntigravityDiscardsAmbiguousAndExpiredQuota() }),
    ("testAntigravityCLIAddsAccountAndSharesTheDesktopCard", { try $0.testAntigravityCLIAddsAccountAndSharesTheDesktopCard() }),
    ("testAntigravityRemovalClearsLegacyAndCurrentCLIReadings", {
        try $0.testAntigravityRemovalClearsLegacyAndCurrentCLIReadings()
    }),
    ("testAntigravityCLIStatusLinePreservesExistingOutputAndCanBeReinstalled", {
        try $0.testAntigravityCLIStatusLinePreservesExistingOutputAndCanBeReinstalled()
    }),
    ("testAntigravityCLISetupReportsTheAccountFromItsOwnSession", {
        try $0.testAntigravityCLISetupReportsTheAccountFromItsOwnSession()
    }),
    ("testAntigravityCLISetupLaunchesAGYAfterConfiguring", {
        try $0.testAntigravityCLISetupLaunchesAGYAfterConfiguring()
    }),
    ("testAntigravityIsolatedLauncherKeepsTheHostLoginEnvironmentSeparate", {
        try $0.testAntigravityIsolatedLauncherKeepsTheHostLoginEnvironmentSeparate()
    }),
    ("testAntigravityCLISetupInstallsOnlyOnRequestAndContinues", {
        try $0.testAntigravityCLISetupInstallsOnlyOnRequestAndContinues()
    }),
    ("testAntigravityCLICollectorSurvivesAppMove", {
        try $0.testAntigravityCLICollectorSurvivesAppMove()
    }),
    ("testAntigravityReadsNativeCLIQuotaAndRequiresMissingIdentity", {
        try $0.testAntigravityReadsNativeCLIQuotaAndRequiresMissingIdentity()
    })
]
for (name, check) in checks {
    let suite = CodexQuotaTests()
    do {
        try suite.setUpWithError()
        try check(suite)
        try suite.tearDownWithError()
        print("PASS \(name)")
    } catch {
        try? suite.tearDownWithError()
        print("FAIL \(name): \(error)")
        exit(1)
    }
}
Task { @MainActor in
    let suite = CodexQuotaTests()
    do {
        try suite.setUpWithError()
        try await suite.testAntigravityRefreshUpdatesMenuBar()
        print("PASS testAntigravityRefreshUpdatesMenuBar")
        try await suite.testAntigravityCLITimerRefreshesQuotaWithoutGuessingIdentity()
        print("PASS testAntigravityCLITimerRefreshesQuotaWithoutGuessingIdentity")
        try await suite.testAntigravityUpdatesEachLinkedCLIProfileWithItsOwnLogin()
        print("PASS testAntigravityUpdatesEachLinkedCLIProfileWithItsOwnLogin")
        try await suite.testAutomaticRecoveryInSameStore()
        try suite.tearDownWithError()
        print("PASS testAutomaticRecoveryInSameStore")
        print("Passed \(checks.count + 4) quota checks")
        exit(0)
    } catch {
        try? suite.tearDownWithError()
        print("FAIL async quota checks: \(error)")
        exit(1)
    }
}
dispatchMain()
