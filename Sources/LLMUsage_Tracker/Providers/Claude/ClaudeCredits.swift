import Foundation
import LLMUsageHistory
import LLMUsagePreferences

/// A calendar month in UTC: the plan's API credits land at its first instant and expire at its
/// last, with nothing carried over.
struct CreditCycle: Equatable, Sendable {
    let start: Date
    let end: Date

    static func containing(_ date: Date) -> CreditCycle {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let interval = utc.dateInterval(of: .month, for: date)!
        return CreditCycle(start: interval.start, end: interval.end)
    }
}

/// What a cycle has cost by Anthropic's own ledger.
struct ClaudeCostReport: Equatable, Sendable {
    /// Dollars, after discounts and before credits: what the credits were spent on.
    var spent: Double
    /// The instant through which the figure is complete. `nil` until Anthropic holds any data
    /// for the range.
    var refreshedAt: Date?
}

protocol ClaudeCostReporting: Sendable {
    func costReport(since: Date) async throws -> ClaudeCostReport
}

/// The Admin API's Usage and Cost Analytics report, asked for without grouping, which comes back
/// as one row totalling the whole range.
struct AdminAPICostReport: ClaudeCostReporting {
    static let url = URL(string: "https://api.anthropic.com/v1/organizations/analytics/cost")!
    private static let version = "2026-10-21"
    private static let beta = "analytics-usage-cost-2026-08-24"
    private static let userAgent = "LLMUsage/"
        + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev")

    private let session: URLSession
    private let apiKey: @Sendable () -> String?

    init(session: URLSession = .shared, apiKey: @escaping @Sendable () -> String?) {
        self.session = session
        self.apiKey = apiKey
    }

    func costReport(since: Date) async throws -> ClaudeCostReport {
        guard let apiKey = apiKey() else { throw UsageError.missingCredentials }
        let request = Self.request(since: since, apiKey: apiKey)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw UsageError.network("Claude credits: \(error.localizedDescription)")
        }
        _ = try validatedHTTPResponse(response, provider: "Claude credits")
        return try Self.mapResponse(data)
    }

    /// `ending_at` is left out: the range then runs to the present, which is all a cycle in
    /// progress has to offer.
    static func request(since: Date, apiKey: String) -> URLRequest {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "starting_at", value: ISO8601DateFormatter().string(from: since))
        ]
        var request = URLRequest(url: components.url!, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: 20)
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(version, forHTTPHeaderField: "anthropic-version")
        request.setValue(beta, forHTTPHeaderField: "anthropic-beta")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    /// Amounts are decimal strings in cents, to six places: `"41280.000000"` is $412.80.
    static func mapResponse(_ data: Data) throws -> ClaudeCostReport {
        let body = try ProviderJSON.object(data)
        let rows = body["data"] as? [[String: Any]] ?? []
        let cents = rows.reduce(0.0) { sum, row in
            sum + (ProviderJSON.number((row["cost"] as? [String: Any])?["amount"]) ?? 0)
        }
        return ClaudeCostReport(spent: cents / 100, refreshedAt: ProviderJSON.iso8601Date(body["data_refreshed_at"]))
    }
}

/// The API credits a Claude Max or Ultra plan drops into its Console organization every month,
/// and what is left of them.
///
/// Nothing reports the balance, so it is reckoned from both ends, and the two never have to
/// agree for long. The Admin API's cost report is the anchor: what the cycle has cost as of its
/// `data_refreshed_at`, which trails the usage by four to twenty-four hours. From that instant on
/// OpenCode's local log carries the figure, one priced row per finished request. Each new report
/// takes over everything up to its own `data_refreshed_at`, absorbing what the log could not see
/// — other machines, other clients, list prices that drifted — so no error outlives a refresh.
///
/// Without an admin key there is no anchor. The line is then the grant less local spend, and it
/// says so with a `~`.
actor ClaudeCredits {
    /// What the plan grants per cycle, in USD. Pro and trials grant nothing.
    static func grantDollars(forPlan plan: String?) -> Double? {
        switch plan?.lowercased() {
        case "max": 100
        case "ultra": 200
        default: nil
        }
    }

    /// The report only moves every four to twenty-four hours, so an hour between readings is
    /// already more often than it changes. A failed reading waits a quarter of an hour before it
    /// is tried again, so a revoked key is not knocked on at every quota tick.
    static let refreshInterval: TimeInterval = 3600
    static let retryInterval: TimeInterval = 900

    private struct Anchor: Equatable {
        var cycle: CreditCycle
        var report: ClaudeCostReport
    }

    private let reporting: any ClaudeCostReporting
    private let adminKey: @Sendable () -> String?
    private let localCost: @Sendable (Date) async throws -> Double?
    private var anchor: Anchor?
    private var attemptedCycle: CreditCycle?
    private var nextFetchAt = Date.distantPast

    init(
        session: URLSession = .shared,
        reporting: (any ClaudeCostReporting)? = nil,
        adminKey: @escaping @Sendable () -> String? = { LLMEnvFile.value("ANTHROPIC_ADMIN_KEY") },
        localCost: @escaping @Sendable (Date) async throws -> Double? = { since in
            try await OpenCodeHistoryProvider.cost(providerID: "anthropic", since: since)
        }
    ) {
        self.reporting = reporting ?? AdminAPICostReport(session: session, apiKey: adminKey)
        self.adminKey = adminKey
        self.localCost = localCost
    }

    func line(plan: String?, now: Date = Date()) async -> MetricLine? {
        guard let grant = Self.grantDollars(forPlan: plan) else { return nil }
        let cycle = CreditCycle.containing(now)
        await refreshAnchor(for: cycle, now: now)
        let anchored = anchor.flatMap { $0.cycle == cycle ? $0.report : nil }
        let localSpent = try? await localCost(anchored?.refreshedAt ?? cycle.start)
        return Self.reckonedLine(grant: grant, cycle: cycle, anchored: anchored, localSpent: localSpent)
    }

    private func refreshAnchor(for cycle: CreditCycle, now: Date) async {
        guard adminKey() != nil else { return }
        // A reading already taken this cycle is kept until it is due for another.
        guard attemptedCycle != cycle || now >= nextFetchAt else { return }
        // Marked before the request goes out: a caller arriving while it is in flight then reads
        // the anchor it has rather than sending the same request again.
        attemptedCycle = cycle
        nextFetchAt = now + Self.retryInterval
        do {
            let report = try await reporting.costReport(since: cycle.start)
            guard let refreshedAt = report.refreshedAt else { throw UsageError.emptyButSuccessful(raw: "") }
            anchor = Anchor(cycle: cycle, report: ClaudeCostReport(spent: report.spent, refreshedAt: refreshedAt))
            nextFetchAt = now + Self.refreshInterval
        } catch {
            // A failed reading leaves the previous anchor where it is. Hours stale is still
            // closer than local spend alone.
        }
    }

    /// The arithmetic on its own, so it can be checked without a clock or a network.
    static func reckonedLine(
        grant: Double,
        cycle: CreditCycle,
        anchored: ClaudeCostReport?,
        localSpent: Double?
    ) -> MetricLine? {
        guard anchored != nil || localSpent != nil else { return nil }
        let spent = (anchored?.spent ?? 0) + (localSpent ?? 0)
        return MetricLine(
            label: "Credits",
            percent: ProviderJSON.percent(spent / grant * 100),
            resetsAt: cycle.end,
            windowIsActive: true,
            amount: UsageAmount(used: spent, total: grant,
                                isEstimated: anchored == nil || localSpent == nil)
        )
    }
}
