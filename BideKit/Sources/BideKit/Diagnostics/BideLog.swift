import Foundation

/// Bide's diagnostics log, shared by the app and its extensions.
///
/// Every event goes to the device console (Console.app, Xcode). Events at
/// `info` and above are also appended to a queue on disk before the call
/// returns, so the lines leading up to a crash or a hang survive it, and are
/// uploaded in batches to the diagnostics endpoint by whichever Bide process
/// runs next. See docs/diagnostics.md.
///
/// **Never log a location.** The server gets arrival timestamps, never where
/// anyone is, and diagnostics are no exception: no coordinates, no tile or
/// invite URLs (they carry the destination's), no place names, no message
/// text. Keys and values that look like location data are dropped before an
/// event is stored (see `DiagnosticsCenter.redact`), but that is a backstop,
/// not permission. Name `meta` keys in snake_case.
public enum BideLog {

    /// Starts persisting and uploading events for this process, installs the
    /// crash recorder, and optionally watches the main thread for hangs.
    /// Call once, as early as possible; later calls are ignored. Events logged
    /// before this reach the console only.
    public static func configure(_ process: BideProcess, watchMainThread: Bool = true) {
        DiagnosticsCenter.shared.configure(process, watchMainThread: watchMainThread)
    }

    /// Console only; never stored or uploaded. For high-frequency detail.
    public static func debug(_ category: String, _ message: String, _ meta: [String: String] = [:]) {
        DiagnosticsCenter.shared.log(.debug, category, message, meta)
    }

    /// Ordinary progress worth seeing when reconstructing what happened.
    public static func info(_ category: String, _ message: String, _ meta: [String: String] = [:]) {
        DiagnosticsCenter.shared.log(.info, category, message, meta)
    }

    /// Unusual but expected: a fallback taken, a retry, a refusal.
    public static func notice(_ category: String, _ message: String, _ meta: [String: String] = [:]) {
        DiagnosticsCenter.shared.log(.notice, category, message, meta)
    }

    /// Something failed. Uploads soon after.
    public static func error(_ category: String, _ message: String, _ meta: [String: String] = [:]) {
        DiagnosticsCenter.shared.log(.error, category, message, meta)
    }

    /// Something that should be impossible, a crash, or a hang. Uploads soon after.
    public static func fault(_ category: String, _ message: String, _ meta: [String: String] = [:]) {
        DiagnosticsCenter.shared.log(.fault, category, message, meta)
    }

    /// Uploads queued events now, from every Bide process. Safe from any
    /// thread; a call while an upload is running returns at once.
    public static func flush() async {
        await DiagnosticsCenter.shared.flush()
    }

    /// Uploads queued events after `delay`, coalescing bursts of calls.
    public static func flushSoon(after delay: TimeInterval = 2) {
        DiagnosticsCenter.shared.flushSoon(after: delay)
    }
}

/// Where diagnostics are sent.
public enum BideDiagnostics {

    /// Served by backend/diagnostics/receiver.py behind the API's Caddy site.
    public static let endpoint = URL(string: "https://bide-api.trybide.app/diag/v1/events")!

    /// Keeps casual traffic out of the endpoint. Like the Supabase publishable
    /// key, it ships in the binary and is not a secret.
    public static let ingestToken = "bdiag_lLvUmwjo4g7SKfjMFSIQFNK-MeXOlLtj"
}

/// Which of Bide's processes wrote an event.
public enum BideProcess: String, Codable, Sendable {
    case app
    case messages
    case widgets
}

/// Event severity, lowest first.
public enum BideLogLevel: String, Codable, Sendable, Comparable, CaseIterable {
    case debug
    case info
    case notice
    case error
    case fault

    private var rank: Int {
        switch self {
        case .debug: 0
        case .info: 1
        case .notice: 2
        case .error: 3
        case .fault: 4
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }
}

/// One event, as queued on disk and sent to the server.
public struct BideLogEvent: Codable, Sendable, Equatable {
    public let time: Date
    public let level: BideLogLevel
    public let process: BideProcess
    public let category: String
    public let message: String
    public let meta: [String: String]
    /// Random per process launch; groups one run's events.
    public let launch: UUID
    /// Order within a launch, since events often share a millisecond.
    public let sequence: Int
    /// Random per installation, and unrelated to the user's account.
    public let install: UUID
    /// "1.0.0 (34)".
    public let build: String
    public let os: String
    /// Hardware model, such as "iPhone17,1".
    public let device: String

    enum CodingKeys: String, CodingKey {
        case time = "t"
        case level = "lvl"
        case process = "proc"
        case category = "cat"
        case message = "msg"
        case meta
        case launch
        case sequence = "seq"
        case install
        case build
        case os
        case device
    }
}
