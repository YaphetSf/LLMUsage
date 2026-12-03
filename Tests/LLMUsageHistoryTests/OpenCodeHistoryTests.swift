import Foundation
import Testing
@testable import LLMUsageHistory

/// Builds a throwaway database with OpenCode's current shape: a `session_message` table of
/// `(id, session_id, type, seq, time_created, time_updated, data)` where `data` is the JSON blob.
/// Written through the `sqlite3` CLI so the tests exercise the production SQL — the aggregation,
/// the JSON extraction and the local-day bucketing are where the bugs live, and a hand-rolled
/// Swift fixture would test none of them.
private struct OpenCodeFixture {
    let directory: URL
    var databasePath: String { directory.appendingPathComponent("opencode.db").path }

    /// `retiredMessageRows` go into the `message` table OpenCode no longer writes, in that table's
    /// own blob shape.
    init(rows: [Row], retiredMessageRows: [Row] = []) throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("opencode-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        var sql = """
            CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT NOT NULL, type TEXT NOT NULL,
            seq INTEGER NOT NULL, time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, data TEXT NOT NULL);

            """
        for (index, row) in rows.enumerated() {
            sql += "INSERT INTO session_message VALUES ('m\(index)', 'ses_\(index)', '\(row.type)', 0, \(row.timeCreatedMilliseconds), \(row.timeCreatedMilliseconds), '\(row.json)');\n"
        }
        if !retiredMessageRows.isEmpty {
            sql += "CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT);\n"
            for (index, row) in retiredMessageRows.enumerated() {
                sql += "INSERT INTO message VALUES ('old\(index)', 'ses_old\(index)', \(row.timeCreatedMilliseconds), '\(row.json)');\n"
            }
        }
        try Self.run(sql: sql, at: databasePath)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: directory) }

    struct Row {
        let timeCreatedMilliseconds: Int64
        let json: String
        var type = "assistant"

        /// Mirrors the blob OpenCode writes, including `reasoning` as a sibling of `output`. It
        /// carries no `total`; the sum is left to the reader. A request finishes four seconds
        /// after its row is created.
        static func assistant(
            at date: Date,
            provider: String,
            model: String,
            input: Int = 0,
            output: Int = 0,
            reasoning: Int = 0,
            cacheRead: Int = 0,
            cacheWrite: Int = 0,
            cost: Double? = 0
        ) -> Row {
            let created = Int64(date.timeIntervalSince1970 * 1000)
            let costJSON = cost.map { String($0) } ?? "null"
            let json = """
                {"time":{"created":\(created),"completed":\(created + 4_000)},\
                "model":{"id":"\(model)","providerID":"\(provider)","variant":"default"},\
                "tokens":{"input":\(input),"output":\(output),"reasoning":\(reasoning),\
                "cache":{"read":\(cacheRead),"write":\(cacheWrite)}},"cost":\(costJSON)}
                """
            return Row(timeCreatedMilliseconds: created, json: json)
        }

        static func user(at date: Date) -> Row {
            let created = Int64(date.timeIntervalSince1970 * 1000)
            return Row(
                timeCreatedMilliseconds: created,
                json: #"{"time":{"created":\#(created)},"text":"summarize this"}"#,
                type: "user"
            )
        }

        /// The blob the retired `message` table holds, where the role and the model sit at the top.
        static func retiredAssistant(at date: Date, provider: String, model: String, input: Int) -> Row {
            Row(
                timeCreatedMilliseconds: Int64(date.timeIntervalSince1970 * 1000),
                json: #"{"role":"assistant","providerID":"\#(provider)","modelID":"\#(model)","tokens":{"input":\#(input),"output":0,"reasoning":0,"cache":{"read":0,"write":0}}}"#
            )
        }
    }

    fileprivate static func run(sql: String, at path: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [path]
        let input = Pipe()
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        input.fileHandleForWriting.write(Data(sql.utf8))
        input.fileHandleForWriting.closeFile()
        process.waitUntilExit()
    }
}

private func scan(
    _ fixture: OpenCodeFixture,
    daysBack: Int = 30,
    now: Date
) async throws -> UsageHistory? {
    let path = fixture.databasePath
    let provider = OpenCodeHistoryProvider(databasePaths: { [path] })
    return try await provider.scanHistory(daysBack: daysBack, now: now)
}

private let noon = Date(timeIntervalSince1970: 1_780_000_000)

// MARK: - The bug this provider exists to fix

@Test func countsBringYourOwnKeyProvidersNotJustOpenCodeHostedOnes() async throws {
    let fixture = try OpenCodeFixture(rows: [
        .assistant(at: noon, provider: "vectide", model: "glm-5.3", input: 1_000, output: 200),
        .assistant(at: noon, provider: "deepseek", model: "deepseek-v4-pro", input: 500, output: 100),
        .assistant(at: noon, provider: "opencode", model: "zen-model", input: 10, output: 5)
    ])
    defer { fixture.cleanUp() }

    let history = try #require(try await scan(fixture, now: noon))
    let models = Set(history.days.flatMap { $0.models.map(\.model) })

    // Filtering to OpenCode's own gateways — what the upstream scanner does — would drop the first
    // two rows entirely, reporting nothing at all for a user who brings their own API keys.
    #expect(models == ["vectide/glm-5.3", "deepseek/deepseek-v4-pro", "opencode/zen-model"])
    #expect(history.tokens.total == 1_815)
}

@Test func foldsReasoningIntoOutputSoTotalsMatchOpenCodesOwnArithmetic() async throws {
    // Taken from a real row shape: reasoning exceeds output, which is only possible because
    // OpenCode reports them as siblings.
    let fixture = try OpenCodeFixture(rows: [
        .assistant(
            at: noon, provider: "deepseek", model: "deepseek-v4-pro",
            input: 40_873, output: 65, reasoning: 185
        )
    ])
    defer { fixture.cleanUp() }

    let history = try #require(try await scan(fixture, now: noon))
    let tokens = history.tokens

    #expect(tokens.output == 250)      // 65 emitted + 185 reasoning
    #expect(tokens.reasoning == 185)   // still reported separately for display
    #expect(tokens.total == 41_123)    // input + output + cache, OpenCode's own arithmetic
}

@Test func readsTheTableOpenCodeWritesNowNotTheRetiredOne() async throws {
    let fixture = try OpenCodeFixture(
        rows: [.assistant(at: noon, provider: "anthropic", model: "claude-opus-5-5", input: 300)],
        retiredMessageRows: [
            // Still in the database and inside the window, but not what OpenCode writes any more.
            .retiredAssistant(at: noon, provider: "anthropic", model: "claude-opus-5-5", input: 900)
        ]
    )
    defer { fixture.cleanUp() }

    let history = try #require(try await scan(fixture, now: noon))

    #expect(history.tokens.input == 300)
    #expect(history.requests == 1)
}

// MARK: - Cost

@Test func costSumsOneProvidersRequestsFinishedAfterTheInstant() async throws {
    let hour = noon.addingTimeInterval(3_600)
    let fixture = try OpenCodeFixture(rows: [
        .assistant(at: noon, provider: "anthropic", model: "claude-opus-5-5", cost: 1.5),
        .assistant(at: hour, provider: "anthropic", model: "claude-opus-5-5-fast", cost: 2.25),
        .assistant(at: hour, provider: "deepseek", model: "deepseek-v4-pro", cost: 9),
        .assistant(at: hour, provider: "anthropic", model: "claude-opus-5-5", cost: nil),
        .user(at: hour)
    ])
    defer { fixture.cleanUp() }
    let paths: @Sendable () throws -> [String] = { [fixture.databasePath] }

    let beforeEverything = try await OpenCodeHistoryProvider.cost(providerID: "anthropic", since: noon.addingTimeInterval(-60), databasePaths: paths)
    let halfPast = try await OpenCodeHistoryProvider.cost(providerID: "anthropic", since: noon.addingTimeInterval(1_800), databasePaths: paths)

    #expect(beforeEverything == 3.75)
    #expect(halfPast == 2.25)
}

@Test func costSumsAcrossDatabasesAndIsNothingWithoutOne() async throws {
    let first = try OpenCodeFixture(rows: [.assistant(at: noon, provider: "anthropic", model: "m", cost: 0.2)])
    let second = try OpenCodeFixture(rows: [.assistant(at: noon, provider: "anthropic", model: "m", cost: 0.05)])
    defer { first.cleanUp(); second.cleanUp() }
    let both: @Sendable () throws -> [String] = { [first.databasePath, second.databasePath] }

    #expect(try await OpenCodeHistoryProvider.cost(providerID: "anthropic", since: noon.addingTimeInterval(-1), databasePaths: both) == 0.25)
    #expect(try await OpenCodeHistoryProvider.cost(providerID: "anthropic", since: noon, databasePaths: { [] }) == nil)
}

// MARK: - Windowing and filtering

@Test func onlyAssistantRowsInsideTheWindowAreCounted() async throws {
    let calendar = Calendar.current
    let old = calendar.date(byAdding: .day, value: -40, to: noon)!
    let recent = calendar.date(byAdding: .day, value: -2, to: noon)!
    let fixture = try OpenCodeFixture(rows: [
        .assistant(at: old, provider: "glm", model: "glm-5.3", input: 111),
        .assistant(at: recent, provider: "glm", model: "glm-5.3", input: 222),
        .user(at: recent)
    ])
    defer { fixture.cleanUp() }

    let history = try #require(try await scan(fixture, daysBack: 30, now: noon))

    #expect(history.tokens.input == 222)
    #expect(history.days.count == 1)
    #expect(history.days.first?.requests == 1)
}

@Test func daysAreBucketedInLocalTimeAndReturnedAscending() async throws {
    let calendar = Calendar.current
    let today = calendar.startOfDay(for: noon).addingTimeInterval(12 * 3_600)
    let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!
    // 23:30 local — a UTC-based bucket would push this onto the following day for most of the
    // Americas, showing usage on a day the user was asleep.
    let lateYesterday = calendar.startOfDay(for: yesterday).addingTimeInterval(23 * 3_600 + 1_800)

    let fixture = try OpenCodeFixture(rows: [
        .assistant(at: today, provider: "glm", model: "glm-5.3", input: 1),
        .assistant(at: lateYesterday, provider: "glm", model: "glm-5.3", input: 2)
    ])
    defer { fixture.cleanUp() }

    let history = try #require(try await scan(fixture, now: noon))

    #expect(history.days.count == 2)
    #expect(history.days.map(\.day) == [
        DailyUsageAccumulator.dayKey(from: yesterday),
        DailyUsageAccumulator.dayKey(from: today)
    ])
    #expect(history.days.first?.tokens.input == 2)
}

@Test func missingDatabaseMeansNotInstalledRatherThanEmpty() async throws {
    let provider = OpenCodeHistoryProvider(databasePaths: { [] })
    #expect(try await provider.scanHistory(daysBack: 30, now: noon) == nil)
}

@Test func presentButEmptyDatabaseYieldsAnEmptyHistory() async throws {
    let fixture = try OpenCodeFixture(rows: [])
    defer { fixture.cleanUp() }

    let history = try #require(try await scan(fixture, now: noon))
    #expect(history.days.isEmpty)
    #expect(history.tokens.total == 0)
}

@Test func unreadableDatabaseThrowsRatherThanReportingZeroUsage() async throws {
    let provider = OpenCodeHistoryProvider(databasePaths: { ["/nonexistent/opencode.db"] })
    await #expect(throws: UsageHistoryError.self) {
        _ = try await provider.scanHistory(daysBack: 30, now: noon)
    }
}

@Test func databaseWithoutSessionMessageNamesItRatherThanReportingNothing() async throws {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("opencode-schema-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("opencode.db").path
    try OpenCodeFixture.run(
        sql: "CREATE TABLE something_else (id TEXT PRIMARY KEY);", at: path
    )

    // An OpenCode release that moves its rows again must surface as a failure that says where it
    // looked, not as an empty history that reads as a quiet month.
    let provider = OpenCodeHistoryProvider(databasePaths: { [path] })
    await #expect(throws: UsageHistoryError.logsUnreadable("\(path): no session_message table")) {
        _ = try await provider.scanHistory(daysBack: 30, now: noon)
    }
}

// MARK: - Paths

@Test func dataDirectoryFollowsOpenCodesOwnResolutionOrder() {
    let home = URL(fileURLWithPath: "/Users/test")

    #expect(OpenCodePaths.dataDirectory(
        environment: ["OPENCODE_DATA_DIR": "~/custom/"], homeDirectory: home
    ) == "/Users/test/custom")

    #expect(OpenCodePaths.dataDirectory(
        environment: ["XDG_DATA_HOME": "/xdg"], homeDirectory: home
    ) == "/xdg/opencode")

    #expect(OpenCodePaths.dataDirectory(
        environment: [:], homeDirectory: home
    ) == "/Users/test/.local/share/opencode")

    // An explicit override outranks XDG.
    #expect(OpenCodePaths.dataDirectory(
        environment: ["OPENCODE_DATA_DIR": "/explicit", "XDG_DATA_HOME": "/xdg"], homeDirectory: home
    ) == "/explicit")
}

@Test func databaseGlobCoversEveryReleaseChannelAndSkipsSidecars() throws {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("opencode-paths-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    for name in ["opencode.db", "opencode-next.db", "opencode.db-wal", "opencode.db-shm", "other.db"] {
        FileManager.default.createFile(atPath: directory.appendingPathComponent(name).path, contents: Data())
    }

    let found = try OpenCodePaths.databaseFiles(in: directory.path).map { ($0 as NSString).lastPathComponent }
    #expect(found == ["opencode-next.db", "opencode.db"])
}

@Test func missingDataDirectoryIsAbsenceNotFailure() throws {
    #expect(try OpenCodePaths.databaseFiles(in: "/nonexistent/opencode").isEmpty)
}
