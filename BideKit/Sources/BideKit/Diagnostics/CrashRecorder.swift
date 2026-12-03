import Foundation
import Darwin

/// Notes a crash where the next launch of the same process can find it.
///
/// A signal handler may only do async-signal-safe work, so everything it
/// writes is prepared here in advance: one line per signal, naming this
/// launch and the signal, written with a single `write` to a marker file
/// that is already open. The handler then restores the default action and
/// re-raises, so the system's own crash report is still produced.
///
/// Uncaught Objective-C exceptions are logged as a fault event in full,
/// since that handler runs before the process is torn down.
enum CrashRecorder {

    private static let signals: [Int32] = [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE]
    private static let slots = 32

    // Written once by `install`, then only read, by the signal handler.
    nonisolated(unsafe) fileprivate static var markerFD: Int32 = -1
    nonisolated(unsafe) fileprivate static var lines: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
    nonisolated(unsafe) fileprivate static var lengths: UnsafeMutablePointer<Int>?

    /// What the marker says about the last launch, or `nil` if it ended
    /// without a crash this recorder saw.
    static func previousCrash(in marker: URL) -> [String: String]? {
        guard let text = try? String(contentsOf: marker, encoding: .utf8) else { return nil }
        let fields = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard fields.count >= 2 else { return nil }
        return ["crashed_launch": fields[0], "signal": fields[1]]
    }

    static func install(marker: URL, launch: UUID) {
        // Truncates the previous launch's marker, already read by the caller.
        let fd = Darwin.open(marker.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { return }

        let table = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: slots)
        table.initialize(repeating: nil, count: slots)
        let sizes = UnsafeMutablePointer<Int>.allocate(capacity: slots)
        sizes.initialize(repeating: 0, count: slots)

        for number in signals where number > 0 && Int(number) < slots {
            guard let line = strdup("\(launch.uuidString) \(name(of: number))\n") else { continue }
            table[Int(number)] = line
            sizes[Int(number)] = strlen(line)
        }

        markerFD = fd
        lines = table
        lengths = sizes
        for number in signals {
            Darwin.signal(number, handleCrashSignal)
        }

        NSSetUncaughtExceptionHandler { exception in
            DiagnosticsCenter.shared.log(.fault, "crash", "Uncaught exception", [
                "name": exception.name.rawValue,
                "reason": exception.reason ?? "",
                "stack": exception.callStackSymbols.prefix(30).joined(separator: "\n"),
            ])
        }
    }

    private static func name(of number: Int32) -> String {
        switch number {
        case SIGABRT: "SIGABRT"
        case SIGSEGV: "SIGSEGV"
        case SIGBUS: "SIGBUS"
        case SIGILL: "SIGILL"
        case SIGTRAP: "SIGTRAP"
        case SIGFPE: "SIGFPE"
        default: "signal-\(number)"
        }
    }
}

/// Async-signal-safe: plain loads and a single `write`.
private func handleCrashSignal(_ number: Int32) {
    let fd = CrashRecorder.markerFD
    if fd >= 0, number > 0, number < 32,
       let line = CrashRecorder.lines?[Int(number)],
       let length = CrashRecorder.lengths?[Int(number)] {
        _ = Darwin.write(fd, line, length)
    }
    Darwin.signal(number, SIG_DFL)
    Darwin.raise(number)
}
