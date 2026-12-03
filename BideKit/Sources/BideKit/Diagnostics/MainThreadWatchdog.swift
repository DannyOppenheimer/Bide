import Foundation

/// Reports a main thread that stops answering.
///
/// A background thread asks the main queue to run an empty block every
/// ``interval``. If the block has not run after ``threshold``, the hang is
/// logged as a fault, with the last event logged before it, and uploaded
/// from this thread, which still works when the main thread does not. When
/// the main thread answers again, the total time it was blocked is logged.
///
/// A process that was suspended also leaves the block unrun for a while, but
/// its main thread answers the moment it resumes; the ``grace`` wait tells
/// that apart from a real hang.
enum MainThreadWatchdog {

    static let threshold: TimeInterval = 2
    static let grace: TimeInterval = 0.5
    static let interval: TimeInterval = 1.5

    static func start() {
        let thread = Thread { watch() }
        thread.name = "app.trybide.diagnostics.watchdog"
        thread.qualityOfService = .utility
        thread.start()
    }

    private static func watch() {
        while true {
            let answered = DispatchSemaphore(value: 0)
            let asked = Date()
            DispatchQueue.main.async { answered.signal() }

            if answered.wait(timeout: .now() + threshold) == .timedOut,
               answered.wait(timeout: .now() + grace) == .timedOut {
                BideLog.fault("watchdog", "Main thread unresponsive", [
                    "waited_s": seconds(since: asked),
                    "last_event": DiagnosticsCenter.shared.lastBreadcrumb,
                ])
                Task.detached(priority: .utility) { await BideLog.flush() }

                answered.wait()
                BideLog.notice("watchdog", "Main thread answering again", [
                    "blocked_s": seconds(since: asked),
                ])
            }

            Thread.sleep(forTimeInterval: interval)
        }
    }

    private static func seconds(since date: Date) -> String {
        String(format: "%.1f", Date().timeIntervalSince(date))
    }
}
