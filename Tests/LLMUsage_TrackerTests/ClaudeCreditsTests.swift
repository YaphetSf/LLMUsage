import Foundation
import LLMUsagePreferences
import Testing
@testable import LLMUsage_Tracker

/// The credits line is a balance reckoned from two sources that never have to agree for long.
/// Each test pins one seam of that reckoning.
@Suite(.serialized)
struct ClaudeCreditsTests {
    /// 2027-01-15T08:00:00Z
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let cycle = CreditCycle(
        start: Date(timeIntervalSince1970: 1_798_761_600),
        end: Date(timeIntervalSince1970: 1_801_440_000)
    )
    private let grant = 100.0

    // MARK: - Cycle and grant

    @Test func theCycleIsTheUTCCalendarMonth() {
        let january = CreditCycle.containing(now)
        #expect(january == cycle)

        let december = CreditCycle.containing(Date(timeIntervalSince1970: 1_796_258_400))
        #expect(december.start == Date(timeIntervalSince1970: 1_796_083_200))
        #expect(december.end == cycle.start)
    }

    @Test func theGrantFollowsThePlan() {
        #expect(ClaudeCredits.grantDollars(forPlan: "Max") == 100)
        #expect(ClaudeCredits.grantDollars(forPlan: "Ultra") == 200)
        #expect(ClaudeCredits.grantDollars(forPlan: "Pro") == nil)
        #expect(ClaudeCredits.grantDollars(forPlan: nil) == nil)
    }

    // MARK: - The arithmetic

    @Test func localSpendIsAddedOnTopOfTheAnchoredSpend() {
        let anchored = ClaudeCostReport(spent: 6, refreshedAt: now.addingTimeInterval(-7200))

        let line = ClaudeCredits.reckonedLine(grant: grant, cycle: cycle, anchored: anchored, localSpent: 0.5)

        #expect(line == MetricLine(
            label: "Credits", percent: 7, resetsAt: cycle.end, windowIsActive: true,
            amount: UsageAmount(used: 6.5, total: grant)
        ))
    }

    @Test func theLineIsAnEstimateWheneverOneSourceIsMissing() {
        let anchored = ClaudeCostReport(spent: 6, refreshedAt: now)

        let unanchored = ClaudeCredits.reckonedLine(grant: grant, cycle: cycle, anchored: nil, localSpent: 6.5)
        let withoutALog = ClaudeCredits.reckonedLine(grant: grant, cycle: cycle, anchored: anchored, localSpent: nil)

        #expect(unanchored?.amount == UsageAmount(used: 6.5, total: grant, isEstimated: true))
        #expect(withoutALog?.amount == UsageAmount(used: 6, total: grant, isEstimated: true))
        #expect(ClaudeCredits.reckonedLine(grant: grant, cycle: cycle, anchored: nil, localSpent: nil) == nil)
    }

    @Test func theAmountShowsWhatIsLeftOrWhatIsSpentAndNeverLessThanZero() {
        let amount = UsageAmount(used: 6.5, total: grant)
        #expect(amount.text(for: .remaining) == "$93.50")
        #expect(amount.text(for: .used) == "$6.50")
        #expect(UsageAmount(used: 6.5, total: grant, isEstimated: true).text(for: .remaining) == "~$93.50")

        let overshot = UsageAmount(used: 120, total: grant)
        #expect(overshot.text(for: .remaining) == "$0.00")
        #expect(overshot.text(for: .used) == "$100.00")
    }

    // MARK: - The Admin API reading

    @Test func theAdminAPIReportSumsEveryRowAndReadsTheRefreshInstant() throws {
        let data = Data(#"""
            {"data":[
              {"starting_at":"2026-12-01T00:00:00Z","ending_at":"2026-12-03T12:00:00Z","group":{},
               "cost":{"amount":"600.000000","list_amount":"600.000000","currency":"USD","requests":100}},
              {"starting_at":"2026-12-01T00:00:00Z","ending_at":"2026-12-03T12:00:00Z","group":{},
               "cost":{"amount":"50.000000","list_amount":"50.000000","currency":"USD","requests":1}}
            ],"has_more":false,"data_refreshed_at":"2026-12-03T08:00:00Z"}
            """#.utf8)
        let empty = Data(#"{"data":[],"has_more":false,"data_refreshed_at":null}"#.utf8)

        #expect(try AdminAPICostReport.mapResponse(data) == ClaudeCostReport(
            spent: 6.5, refreshedAt: Date(timeIntervalSince1970: 1_796_284_800)
        ))
        #expect(try AdminAPICostReport.mapResponse(empty) == ClaudeCostReport(spent: 0, refreshedAt: nil))
    }

    @Test func theReportRequestCarriesTheAdminKeyAndAsksForTheCycleToNow() throws {
        let request = AdminAPICostReport.request(since: cycle.start, apiKey: "sk-ant-admin01-test")

        let components = try #require(URLComponents(url: request.url!, resolvingAgainstBaseURL: false))
        #expect(request.url?.host == "api.anthropic.com")
        #expect(request.url?.path == "/v1/organizations/analytics/cost")
        #expect(components.queryItems?.map(\.name) == ["starting_at"])
        #expect(components.queryItems?.first?.value == "2027-01-01T00:00:00Z")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == "sk-ant-admin01-test")
        #expect(request.value(forHTTPHeaderField: "anthropic-beta") == "analytics-usage-cost-2026-08-24")
        #expect(request.value(forHTTPHeaderField: "anthropic-version") == "2026-10-21")
    }

    // MARK: - Putting the two together

    @Test func localSpendIsCountedFromTheAnchorsRefreshInstant() async throws {
        let refreshedAt = now.addingTimeInterval(-7200)
        let reporting = FakeCostReporting { _ in ClaudeCostReport(spent: 6, refreshedAt: refreshedAt) }
        let local = LocalCost(0.5)
        let credits = ClaudeCredits(reporting: reporting, adminKey: { "key" },
                                    localCost: { try await local.call($0) })

        let line = try #require(await credits.line(plan: "Max", now: now))

        #expect(reporting.asked.value == [cycle.start])
        #expect(local.asked.value == [refreshedAt])
        #expect(line.amount == UsageAmount(used: 6.5, total: grant))
    }

    @Test func withoutAnAdminKeyNothingIsAskedAndTheLogCarriesTheWholeCycle() async throws {
        let reporting = FakeCostReporting { _ in ClaudeCostReport(spent: 99, refreshedAt: now) }
        let local = LocalCost(6.5)
        let credits = ClaudeCredits(reporting: reporting, adminKey: { nil },
                                    localCost: { try await local.call($0) })

        let line = try #require(await credits.line(plan: "Max", now: now))

        #expect(reporting.asked.value.isEmpty)
        #expect(local.asked.value == [cycle.start])
        #expect(line.amount == UsageAmount(used: 6.5, total: grant, isEstimated: true))
    }

    @Test func aPlanWithoutCreditsGetsNoLineAndAsksForNothing() async throws {
        let reporting = FakeCostReporting { _ in ClaudeCostReport(spent: 99, refreshedAt: now) }
        let local = LocalCost(6.5)
        let credits = ClaudeCredits(reporting: reporting, adminKey: { "key" },
                                    localCost: { try await local.call($0) })

        #expect(await credits.line(plan: "Pro", now: now) == nil)
        #expect(reporting.asked.value.isEmpty)
        #expect(local.asked.value.isEmpty)
    }

    @Test func aReadingIsTakenOnceAnHour() async throws {
        let reporting = FakeCostReporting { _ in ClaudeCostReport(spent: 1, refreshedAt: now) }
        let credits = ClaudeCredits(reporting: reporting, adminKey: { "key" }, localCost: { _ in 0 })

        _ = await credits.line(plan: "Max", now: now)
        _ = await credits.line(plan: "Max", now: now.addingTimeInterval(1800))
        #expect(reporting.asked.value.count == 1)

        _ = await credits.line(plan: "Max", now: now.addingTimeInterval(3600))
        #expect(reporting.asked.value.count == 2)
    }

    @Test func aFailedReadingIsRetriedAfterAQuarterHourAndTheLastOneStands() async throws {
        let attempts = Locked(0)
        let reporting = FakeCostReporting { _ in
            if attempts.update({ $0 += 1; return $0 }) > 1 { throw UsageError.authExpired }
            return ClaudeCostReport(spent: 6, refreshedAt: now.addingTimeInterval(-7200))
        }
        let credits = ClaudeCredits(reporting: reporting, adminKey: { "key" }, localCost: { _ in 0.5 })

        _ = await credits.line(plan: "Max", now: now)
        let anHourOn = try #require(await credits.line(plan: "Max", now: now.addingTimeInterval(3600)))
        #expect(reporting.asked.value.count == 2)
        // The hour-old reading is still the anchor, so this is no estimate.
        #expect(anHourOn.amount == UsageAmount(used: 6.5, total: grant))

        _ = await credits.line(plan: "Max", now: now.addingTimeInterval(4200))
        #expect(reporting.asked.value.count == 2)
        _ = await credits.line(plan: "Max", now: now.addingTimeInterval(4500))
        #expect(reporting.asked.value.count == 3)
    }

    @Test func aNewCycleIsAskedForStraightAway() async throws {
        let reporting = FakeCostReporting {
            ClaudeCostReport(spent: 0, refreshedAt: $0 == cycle.start ? now : cycle.end)
        }
        let local = LocalCost(0)
        let credits = ClaudeCredits(reporting: reporting, adminKey: { "key" },
                                    localCost: { try await local.call($0) })

        _ = await credits.line(plan: "Max", now: now)
        let february = try #require(await credits.line(plan: "Max", now: cycle.end.addingTimeInterval(300)))

        #expect(reporting.asked.value == [cycle.start, cycle.end])
        #expect(local.asked.value == [now, cycle.end])
        #expect(february.resetsAt == cycle.end.addingTimeInterval(28 * 86_400))
    }
}

private final class FakeCostReporting: ClaudeCostReporting, @unchecked Sendable {
    let asked = Locked<[Date]>([])
    private let outcome: @Sendable (Date) throws -> ClaudeCostReport

    init(_ outcome: @escaping @Sendable (Date) throws -> ClaudeCostReport) {
        self.outcome = outcome
    }

    func costReport(since: Date) async throws -> ClaudeCostReport {
        asked.update { $0.append(since) }
        return try outcome(since)
    }
}

private final class LocalCost: @unchecked Sendable {
    let asked = Locked<[Date]>([])
    private let value: Double?

    init(_ value: Double?) {
        self.value = value
    }

    func call(_ since: Date) async throws -> Double? {
        asked.update { $0.append(since) }
        return value
    }
}
