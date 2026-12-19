import Foundation

/// Snapshot of one provider's quota after a single fetch. The menu-bar tracker writes a
/// `[ProviderSnapshot]` to the shared defaults suite on every refresh; the control center
/// reads it back so its Overview page shows the same numbers without re-fetching.
public struct ProviderSnapshot: Sendable, Codable, Identifiable {
    public let id: String
    public let displayName: String
    public let result: SnapshotResult

    public init(id: String, displayName: String, result: SnapshotResult) {
        self.id = id
        self.displayName = displayName
        self.result = result
    }
}

public struct Usage: Equatable, Sendable, Codable {
    public var plan: String?
    public var lines: [MetricLine]

    public init(plan: String? = nil, lines: [MetricLine]) {
        self.plan = plan
        self.lines = lines
    }

    /// The lines a card draws. A plan's API credits are the one line counted in units rather than
    /// as a share of a window, and the one the user can hide.
    public func lines(showingCredits: Bool) -> [MetricLine] {
        showingCredits ? lines : lines.filter { $0.amount == nil }
    }

    /// The plan-wide weekly window.
    public var weekly: MetricLine? { lines.first { $0.label == "Weekly" } }

    /// The quota that runs out first, which every compact surface leads with: the 5-hour session
    /// where the plan has one, otherwise the first narrower share of the week. Claude Ultra has
    /// no session window and its Fable share is what binds.
    public var leading: MetricLine? {
        let quotas = lines.filter { $0.percent != nil && $0.amount == nil }
        return quotas.first { $0.label == "Session" }
            ?? quotas.first { $0.label != "Weekly" }
            ?? quotas.first
            ?? lines.first { $0.percent != nil }
    }
}

/// A quota measured in units rather than percent — the dollars of API credit a plan grants, for
/// one. The line's `percent` still carries the used share, so every meter, tone and strip treats
/// the line like any other; only the figure the row shows comes from here.
public struct UsageAmount: Equatable, Sendable, Codable {
    public var used: Double
    public var total: Double
    /// The figure is reckoned from a local log and has not been reconciled against the vendor's
    /// own books, so it is shown with a `~`.
    public var isEstimated: Bool

    public init(used: Double, total: Double, isEstimated: Bool = false) {
        self.used = used
        self.total = total
        self.isEstimated = isEstimated
    }

    /// Never below zero: an estimate can overshoot, a balance cannot.
    public var remaining: Double { max(0, total - used) }

    public func value(for mode: UsageDisplayMode) -> Double {
        mode == .used ? min(used, total) : remaining
    }

    public func text(for mode: UsageDisplayMode, symbol: String = "$") -> String {
        let figure = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value(for: mode))
        return "\(isEstimated ? "~" : "")\(symbol)\(figure)"
    }
}

public struct MetricLine: Equatable, Sendable, Codable {
    public var label: String
    /// Percent of the quota that is used.
    public var percent: Int?
    public var text: String?
    public var resetsAt: Date?
    /// Whether this quota window has actually opened. Some providers publish a moving,
    /// future reset for an idle window, so `resetsAt > now` is not evidence of activity.
    public var windowIsActive: Bool?
    /// Set when the quota counts units, so the row shows `$93.07` where its bar shows a share.
    public var amount: UsageAmount?

    public init(label: String, percent: Int? = nil, text: String? = nil, resetsAt: Date? = nil,
                windowIsActive: Bool? = nil, amount: UsageAmount? = nil) {
        self.label = label
        self.percent = percent
        self.text = text
        self.resetsAt = resetsAt
        self.windowIsActive = windowIsActive
        self.amount = amount
    }
}

/// Concrete-decoded result. We re-wrap the standard `Result<Usage, UsageError>` so the JSON
/// shape stays stable across new `UsageError` cases — the control center doesn't need to
/// know every error variant to display the snapshot it reads back from defaults.
public enum SnapshotResult: Sendable, Codable {
    case success(Usage)
    case missingCredentials
    case authExpired
    case network(String)
    case noPlan
    case rateLimited(retryAfter: Int?)
    case emptyButSuccessful(raw: String)
}
