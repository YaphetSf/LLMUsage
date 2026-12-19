import Foundation
import LLMUsagePreferences
import Testing
@testable import LLMUsage_Tracker

/// The tracker renews Claude Code's OAuth login itself instead of waiting for the CLI to run.
@Suite(.serialized)
struct ClaudeLoginRenewalTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func expiredLoginIsRenewedAndWrittenBackBesideTheRestOfTheEntry() async throws {
        let directory = try makeConfigDirectory(expiresAt: now.addingTimeInterval(-60))
        let calls = StubServer.start { request in
            request.url == ClaudeCredentialStore.tokenURL
                ? (200, #"{"access_token":"new-access","refresh_token":"new-refresh","expires_in":28800,"scope":"user:inference user:profile"}"#)
                : (200, #"{"five_hour":{"utilization":12,"resets_at":"2027-01-15T12:00:00Z"}}"#)
        }

        let usage = try await provider(directory).fetchUsage()

        #expect(usage.lines.map(\.percent) == [12])
        #expect(usage.plan == "Ultra")
        let requests = calls()
        #expect(requests.compactMap(\.url?.host) == ["platform.claude.com", "api.anthropic.com"])
        let grant = try #require(try JSONSerialization.jsonObject(with: requests[0].bodyData) as? [String: Any])
        #expect(grant["grant_type"] as? String == "refresh_token")
        #expect(grant["refresh_token"] as? String == "old-refresh")
        #expect(grant["scope"] as? String == "user:inference user:profile")
        #expect(requests[1].value(forHTTPHeaderField: "Authorization") == "Bearer new-access")
        let root = try readCredentials(directory)
        let oauth = try #require(root["claudeAiOauth"] as? [String: Any])
        #expect(oauth["accessToken"] as? String == "new-access")
        #expect(oauth["refreshToken"] as? String == "new-refresh")
        #expect(oauth["expiresAt"] as? Int == Int(now.timeIntervalSince1970 * 1000) + 28_800_000)
        #expect(oauth["subscriptionType"] as? String == "max")
        #expect((root["mcpOAuth"] as? [String: Any])?["server"] as? String == "kept")
        let permissions = try FileManager.default.attributesOfItem(
            atPath: directory.appendingPathComponent(".credentials.json").path
        )[.posixPermissions] as? Int
        #expect(permissions == 0o600)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent(".oauth_refresh.lock").path))
    }

    @Test func liveLoginIsUsedWithoutRenewal() async throws {
        let directory = try makeConfigDirectory(expiresAt: now.addingTimeInterval(3600))
        let calls = StubServer.start { _ in (200, #"{"five_hour":{"utilization":3}}"#) }

        _ = try await provider(directory).fetchUsage()

        #expect(calls().compactMap(\.url?.host) == ["api.anthropic.com"])
    }

    @Test func rejectedTokenIsRenewedOnceAndRetried() async throws {
        let directory = try makeConfigDirectory(expiresAt: now.addingTimeInterval(3600))
        let calls = StubServer.start { request in
            if request.url == ClaudeCredentialStore.tokenURL {
                return (200, #"{"access_token":"new-access","expires_in":28800}"#)
            }
            let fresh = request.value(forHTTPHeaderField: "Authorization") == "Bearer new-access"
            return fresh ? (200, #"{"five_hour":{"utilization":3}}"#) : (401, "{}")
        }

        _ = try await provider(directory).fetchUsage()

        #expect(calls().compactMap(\.url?.host) == ["api.anthropic.com", "platform.claude.com", "api.anthropic.com"])
        let oauth = try #require(try readCredentials(directory)["claudeAiOauth"] as? [String: Any])
        #expect(oauth["refreshToken"] as? String == "old-refresh")
    }

    @Test func deadRefreshTokenReportsAnExpiredLogin() async throws {
        let directory = try makeConfigDirectory(expiresAt: now.addingTimeInterval(-60))
        _ = StubServer.start { _ in (400, #"{"error":"invalid_grant"}"#) }

        await #expect(throws: UsageError.authExpired) {
            try await provider(directory).fetchUsage()
        }
        let oauth = try #require(try readCredentials(directory)["claudeAiOauth"] as? [String: Any])
        #expect(oauth["accessToken"] as? String == "old-access")
    }

    @Test func refreshLockYieldsToALiveHolderAndTakesOverAnAbandonedOne() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent(".oauth_refresh.lock").path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)

        #expect(ClaudeRefreshLock.tryAcquire([path]) == nil)
        #expect(FileManager.default.fileExists(atPath: path))

        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-90)], ofItemAtPath: path)
        let lock = try #require(ClaudeRefreshLock.tryAcquire([path]))
        #expect(FileManager.default.fileExists(atPath: path))
        lock.release()
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func keychainServiceFollowsTheConfigDirectoryLikeClaudeCode() {
        #expect(ClaudeCredentialStore.keychainService(configDirectory: nil) == "Claude Code-credentials")
        #expect(ClaudeCredentialStore.keychainService(configDirectory: "/tmp/claude-alt")
            == "Claude Code-credentials-04923786")
        #expect(ClaudeCredentialStore.keychainAccount(["USER": "ding"]) == "ding")
        #expect(ClaudeCredentialStore.keychainAccount(["USER": "a b"]) == "claude-code-user")
    }

    /// The login keeps the plan it was signed in under. Claude Code's refetched profile is where
    /// a move between Max and Ultra shows, in either direction.
    @Test func planFollowsTheRefetchedProfileOverTheLogin() {
        func plan(login: [String: Any], profile: [String: Any]?) -> String? {
            var oauth = login
            oauth["accessToken"] = "token"
            return ClaudeCredentialStore.credential(from: ["claudeAiOauth": oauth], profile: profile)?.plan
        }
        let max = ["subscriptionType": "max", "rateLimitTier": "default_claude_max_5x", "organizationUuid": "org"]
        let ultra = ["subscriptionType": "max", "rateLimitTier": "default_claude_max_20x", "organizationUuid": "org"]
        func profile(_ tier: String, organization: String = "org") -> [String: Any] {
            ["organizationType": "claude_max", "organizationRateLimitTier": tier, "organizationUuid": organization]
        }

        #expect(plan(login: max, profile: nil) == "Max")
        #expect(plan(login: ultra, profile: nil) == "Ultra")
        #expect(plan(login: max, profile: profile("default_claude_max_20x")) == "Ultra")
        #expect(plan(login: ultra, profile: profile("default_claude_max_5x")) == "Max")
        // Another account's profile says nothing about this login.
        #expect(plan(login: max, profile: profile("default_claude_max_20x", organization: "other")) == "Max")
        #expect(plan(login: [:], profile: ["organizationType": "claude_pro"]) == "Pro")
        #expect(plan(login: [:], profile: nil) == nil)
    }

    @Test func fileLoginWrittenOverSSHSupersedesAnOlderKeychainEntry() {
        func credential(expiresAt: Date?) -> ClaudeCredentialStore.Credential {
            .init(accessToken: "token", refreshToken: nil, expiresAt: expiresAt, scopes: [], plan: nil)
        }
        let older = credential(expiresAt: now.addingTimeInterval(-3600))
        let newer = credential(expiresAt: now.addingTimeInterval(3600))

        #expect(ClaudeCredentialStore.fileSupersedes(keychain: older, file: newer))
        #expect(!ClaudeCredentialStore.fileSupersedes(keychain: newer, file: older))
        #expect(!ClaudeCredentialStore.fileSupersedes(keychain: newer, file: newer))
        #expect(!ClaudeCredentialStore.fileSupersedes(keychain: older, file: credential(expiresAt: nil)))
    }

    private func store(_ directory: URL) -> ClaudeCredentialStore {
        let now = now
        return ClaudeCredentialStore(configDirectory: directory, keychain: nil, session: StubServer.session, now: { now })
    }

    private func makeConfigDirectory(expiresAt: Date) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let root: [String: Any] = [
            "mcpOAuth": ["server": "kept"],
            "claudeAiOauth": [
                "accessToken": "old-access",
                "refreshToken": "old-refresh",
                "expiresAt": Int(expiresAt.timeIntervalSince1970 * 1000),
                "scopes": ["user:inference", "user:profile"],
                "subscriptionType": "max",
                "rateLimitTier": "default_claude_max_20x"
            ]
        ]
        try JSONSerialization.data(withJSONObject: root)
            .write(to: directory.appendingPathComponent(".credentials.json"))
        return directory
    }

    private func readCredentials(_ directory: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: directory.appendingPathComponent(".credentials.json"))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func thePlansCreditsRideUnderTheSubscriptionWindows() async throws {
        let directory = try makeConfigDirectory(expiresAt: now.addingTimeInterval(3600))
        let calls = StubServer.start { request in
            if request.url?.path == "/v1/organizations/analytics/cost" {
                return (200, #"{"data":[{"cost":{"amount":"600.000000"}}],"data_refreshed_at":"2026-12-02T07:00:00Z"}"#)
            }
            return (200, #"{"five_hour":{"utilization":12,"resets_at":"2027-01-15T12:00:00Z"}}"#)
        }
        // Ultra in this fixture: a $200 grant.
        let credits = ClaudeCredits(session: StubServer.session, adminKey: { "sk-ant-admin01-test" },
                                    localCost: { _ in 0.5 })

        let usage = try await provider(directory, credits: credits).fetchUsage()

        #expect(usage.lines.map(\.label) == ["Session", "Credits"])
        #expect(usage.lines[1].amount == UsageAmount(used: 6.5, total: 200))
        #expect(usage.lines[1].percent == 3)
        #expect(calls().contains { $0.value(forHTTPHeaderField: "x-api-key") == "sk-ant-admin01-test" })
    }

    /// The plan in this fixture is Ultra, which grants credits. These tests are about the login,
    /// so the credits are given neither an admin key nor a local log to reckon from.
    private func provider(_ directory: URL, credits: ClaudeCredits? = nil) -> ClaudeProvider {
        ClaudeProvider(
            session: StubServer.session,
            credentials: store(directory),
            credits: credits ?? ClaudeCredits(session: StubServer.session, adminKey: { nil },
                                              localCost: { _ in nil })
        )
    }
}
