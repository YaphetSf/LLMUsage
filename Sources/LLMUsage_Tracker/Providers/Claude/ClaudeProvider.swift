import Foundation
import LLMUsagePreferences

struct ClaudeProvider: UsageProvider {
    let id = "claude"
    let displayName = "Claude"

    private static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    private let session: URLSession
    private let credentials: ClaudeCredentialStore
    private let credits: ClaudeCredits

    init(session: URLSession = .shared, credentials: ClaudeCredentialStore? = nil,
         credits: ClaudeCredits? = nil) {
        self.session = session
        self.credentials = credentials ?? ClaudeCredentialStore(session: session)
        self.credits = credits ?? ClaudeCredits(session: session)
    }

    func fetchUsage() async throws -> Usage {
        var credential = try await credentials.validCredential()
        var (data, response) = try await requestUsage(bearerToken: credential.accessToken)
        if (response as? HTTPURLResponse)?.statusCode == 401 {
            credential = try await credentials.refresh(replacing: credential.accessToken)
            (data, response) = try await requestUsage(bearerToken: credential.accessToken)
        }
        _ = try validatedHTTPResponse(response, provider: displayName)
        var usage = try Self.mapResponse(data, plan: credential.plan)
        // The plan's API credits ride under its subscription windows. A card that cannot
        // reckon them still shows the windows.
        if let credits = await credits.line(plan: credential.plan) {
            usage.lines.append(credits)
        }
        return usage
    }

    private func requestUsage(bearerToken: String) async throws -> (Data, URLResponse) {
        let request = URLRequest.usageRequest(
            url: Self.usageURL,
            bearerToken: bearerToken,
            headers: [
                "anthropic-beta": "oauth-2025-04-20",
                "User-Agent": "claude-code/2.1.69"
            ]
        )
        do {
            return try await session.data(for: request)
        } catch {
            throw UsageError.network("Claude: \(error.localizedDescription)")
        }
    }

    static func mapResponse(_ data: Data, plan: String? = nil) throws -> Usage {
        let body = try ProviderJSON.object(data)
        // Which windows exist is the plan's business: Ultra has no 5-hour session, Max and Ultra
        // cap a model's share of the week. A window the response leaves out gets no line.
        let windows = [(key: "five_hour", label: "Session"), (key: "seven_day", label: "Weekly")]
        var lines = windows.compactMap { window in
            (body[window.key] as? [String: Any]).flatMap {
                line(label: window.label, usedPercent: $0["utilization"], resetsAt: $0["resets_at"])
            }
        }
        // A share of the week reserved for one model, named as the usage page names it.
        for limit in body["limits"] as? [[String: Any]] ?? [] where limit["kind"] as? String == "weekly_scoped" {
            let model = (limit["scope"] as? [String: Any])?["model"] as? [String: Any]
            guard let label = (model?["display_name"] as? String) ?? (limit["scope_key"] as? String)?.capitalized,
                  let line = line(label: label, usedPercent: limit["percent"], resetsAt: limit["resets_at"])
            else { continue }
            lines.append(line)
        }
        return Usage(plan: plan, lines: lines)
    }

    private static func line(label: String, usedPercent: Any?, resetsAt: Any?) -> MetricLine? {
        guard let usedPercent = ProviderJSON.number(usedPercent),
              let percent = ProviderJSON.percent(usedPercent)
        else { return nil }
        return MetricLine(
            label: label,
            percent: percent,
            text: nil,
            resetsAt: ProviderJSON.iso8601Date(resetsAt),
            windowIsActive: usedPercent > 0
        )
    }
}
