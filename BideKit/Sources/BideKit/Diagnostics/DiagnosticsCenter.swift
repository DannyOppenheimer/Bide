import Foundation
import Darwin
import os

/// Process-wide state behind ``BideLog``: the launch context, the on-disk
/// queue, and upload scheduling.
///
/// Each process appends only to its own queue file (`events-<process>.jsonl`)
/// in the App Group container, opening and closing it per event so that a
/// line is on disk when the call returns. Uploading seals a queue by renaming
/// it, so the next event starts a fresh file; see ``DiagnosticsUploader``.
final class DiagnosticsCenter: @unchecked Sendable {

    static let shared = DiagnosticsCenter()

    struct Context: Sendable {
        let process: BideProcess
        let launch: UUID
        let install: UUID
        let build: String
        let os: String
        let device: String
    }

    /// Past this, a process's queue takes only errors and faults until it is
    /// uploaded, so a logging loop cannot fill the device.
    static let queueLimit: Int64 = 1_000_000

    let directory: URL

    // Guarded by `lock`.
    private let lock = NSLock()
    private var context: Context?
    private var sequence = 0
    private var breadcrumb = "none"
    private var isFlushing = false
    private var isFlushScheduled = false
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    init(directory: URL = DiagnosticsCenter.defaultDirectory()) {
        self.directory = directory
    }

    static func defaultDirectory() -> URL {
        let fileManager = FileManager.default
        let caches = fileManager
            .containerURL(forSecurityApplicationGroupIdentifier: BideAppGroup.identifier)?
            .appendingPathComponent("Library/Caches", isDirectory: true)
            ?? fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("Diagnostics", isDirectory: true)
    }

    static func queueURL(in directory: URL, for process: BideProcess) -> URL {
        directory.appendingPathComponent("events-\(process.rawValue).jsonl")
    }

    // MARK: - Configuration

    func configure(_ process: BideProcess, watchMainThread: Bool, installCrashRecorder: Bool = true) {
        let context = Context(
            process: process,
            launch: UUID(),
            install: Self.installID(),
            build: Self.buildString(),
            os: Self.osString(),
            device: Self.deviceModel()
        )
        let isFirst = lock.withLock {
            guard self.context == nil else { return false }
            self.context = context
            return true
        }
        guard isFirst else { return }

        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        if installCrashRecorder {
            let marker = directory.appendingPathComponent("crash-\(process.rawValue).marker")
            if let previous = CrashRecorder.previousCrash(in: marker) {
                log(.fault, "crash", "Previous launch crashed", previous)
            }
            CrashRecorder.install(marker: marker, launch: context.launch)
        }

        log(.info, "lifecycle", "Process started", [
            "pid": String(ProcessInfo.processInfo.processIdentifier),
        ])

        if watchMainThread { MainThreadWatchdog.start() }
        flushSoon(after: 5)
    }

    // MARK: - Logging

    func log(_ level: BideLogLevel, _ category: String, _ message: String, _ meta: [String: String]) {
        let meta = Self.redact(meta)
        let message = Self.clip(message, to: 1_000)

        Logger(subsystem: "app.trybide.bide", category: category).log(
            level: level.osLogType,
            "\(message, privacy: .public)\(Self.describe(meta), privacy: .public)"
        )
        guard level > .debug else { return }

        let stored: Bool = lock.withLock {
            guard let context else { return false }
            sequence += 1
            breadcrumb = "\(category): \(message)"
            let event = BideLogEvent(
                time: Date(),
                level: level,
                process: context.process,
                category: Self.clip(category, to: 64),
                message: message,
                meta: meta,
                launch: context.launch,
                sequence: sequence,
                install: context.install,
                build: context.build,
                os: context.os,
                device: context.device
            )
            // Appended under the lock so a process's lines stay in sequence order.
            append(event, to: Self.queueURL(in: directory, for: context.process))
            return true
        }

        if stored, level >= .error { flushSoon(after: 1) }
    }

    /// The last stored event, for the hang report. Never waits: the thread
    /// asking may be the only one still running.
    var lastBreadcrumb: String {
        guard lock.try() else { return "unavailable (log busy)" }
        defer { lock.unlock() }
        return breadcrumb
    }

    private func append(_ event: BideLogEvent, to queue: URL) {
        guard var line = try? encoder.encode(event) else { return }
        line.append(0x0A)

        let fd = Darwin.open(queue.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }

        var info = stat()
        if fstat(fd, &info) == 0, Int64(info.st_size) > Self.queueLimit, event.level < .error {
            return
        }
        _ = line.withUnsafeBytes { buffer in
            Darwin.write(fd, buffer.baseAddress, buffer.count)
        }
    }

    // MARK: - Uploading

    func flushSoon(after delay: TimeInterval) {
        let shouldSchedule = lock.withLock {
            guard context != nil, !isFlushScheduled else { return false }
            isFlushScheduled = true
            return true
        }
        guard shouldSchedule else { return }

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [self] in
            lock.withLock { isFlushScheduled = false }
            Task.detached(priority: .utility) { await self.flush() }
        }
    }

    func flush() async {
        let shouldFlush = lock.withLock {
            guard context != nil, !isFlushing else { return false }
            isFlushing = true
            return true
        }
        guard shouldFlush else { return }

        await DiagnosticsUploader(directory: directory).flush()
        lock.withLock { isFlushing = false }
    }

    // MARK: - Redaction

    /// Key words that mark location data, matching the schema check in
    /// backend/tests/01_rls_tests.sql, plus URLs, which carry coordinates.
    private static let locationWords: Set<String> = [
        "lat", "lng", "lon", "long", "latitude", "longitude",
        "coord", "coords", "coordinate", "coordinates", "geo",
        "location", "position", "heading", "speed", "accuracy", "altitude",
        "url", "query", "destination", "place", "address", "flight",
    ]

    /// Drops location-like entries and caps sizes.
    static func redact(_ meta: [String: String]) -> [String: String] {
        var kept: [String: String] = [:]
        for (key, value) in meta.sorted(by: { $0.key < $1.key }).prefix(30)
        where !isLocationLike(key: key, value: value) {
            kept[clip(key, to: 64)] = clip(value, to: 2_000)
        }
        return kept
    }

    static func isLocationLike(key: String, value: String) -> Bool {
        let words = key
            .replacingOccurrences(of: "([a-z])([A-Z])", with: "$1_$2", options: .regularExpression)
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
        if words.contains(where: locationWords.contains) { return true }
        // Tile and invite links carry the destination's coordinates.
        let lowered = value.lowercased()
        return lowered.contains("lat=") || lowered.contains("lng=")
    }

    static func clip(_ text: String, to limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    private static func describe(_ meta: [String: String]) -> String {
        guard !meta.isEmpty else { return "" }
        return " " + meta.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
    }

    // MARK: - Context

    private static func installID() -> UUID {
        let defaults = UserDefaults.bideShared
        let key = "bide.diagnostics.installID"
        if let stored = defaults.string(forKey: key).flatMap(UUID.init(uuidString:)) {
            return stored
        }
        let id = UUID()
        defaults.set(id.uuidString, forKey: key)
        return id
    }

    private static func buildString() -> String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    private static func osString() -> String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        #if os(iOS)
        let name = "iOS"
        #else
        let name = "macOS"
        #endif
        return "\(name) \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    private static func deviceModel() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

extension BideLogLevel {

    var osLogType: OSLogType {
        switch self {
        case .debug: .debug
        case .info: .info
        case .notice: .default
        case .error: .error
        case .fault: .fault
        }
    }
}
