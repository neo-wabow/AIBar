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
        snapshot.antigravity.scopedLimits = AntigravityUsage.parse(payload, now: now)
        let limits = snapshot.antigravity.scopedLimits
        try expectEqual(limits.map(\.label), ["Gemini · 5 小時", "Gemini · 一週", "Claude + GPT · 一週"])
        try expectEqual(limits.map { $0.window.remainingPercent }, [0, 25, 50])
        try expectEqual(limits.map { $0.window.isExpired }, [true, false, false])
        try expectEqual(snapshot.antigravity.antigravityRemaining(at: now), 25)
        try expectEqual(snapshot.orderedProviders(customOrder: [], mode: .antigravity).map(\.kind), [.antigravity])
        try expectEqual(snapshot.orderedProviders(customOrder: ["antigravity"], mode: .all).map(\.kind),
                        [.antigravity, .codex, .claude])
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
        let store = UsageStore(
            preferences: preferences,
            collectCodex: { _ in (ProviderUsage(kind: .codex), false) },
            collectClaude: { UsageSnapshot() },
            collectAntigravity: {
                var usage = ProviderUsage(kind: .antigravity)
                usage.scopedLimits = [
                    ScopedLimit(label: "Gemini · 5 小時", window: RateWindow(usedPercent: 20)),
                    ScopedLimit(label: "Gemini · 一週", window: RateWindow(usedPercent: 75))
                ]
                return usage
            }
        )
        await store.refresh()
        for _ in 0..<40 {
            if !store.isRefreshing { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        try expectEqual(store.isRefreshing, false)
        try expectEqual(store.menuBarLines.map(\.code), ["AG"])
        try expectEqual(store.menuBarLines.map(\.value), ["25%"])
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
            collectAntigravity: { ProviderUsage(kind: .antigravity) }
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
    ("testAntigravityQuotaGroupsAndDisplayMode", { try $0.testAntigravityQuotaGroupsAndDisplayMode() })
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
        try await suite.testAutomaticRecoveryInSameStore()
        try suite.tearDownWithError()
        print("PASS testAutomaticRecoveryInSameStore")
        print("Passed \(checks.count + 2) quota checks")
        exit(0)
    } catch {
        try? suite.tearDownWithError()
        print("FAIL async quota checks: \(error)")
        exit(1)
    }
}
dispatchMain()
