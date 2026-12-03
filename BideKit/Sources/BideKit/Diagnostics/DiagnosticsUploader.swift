import Foundation

/// Sends queued diagnostics to the server.
///
/// Files in the diagnostics directory move through three names:
///
/// - `events-<process>.jsonl`: the live queue one process appends to.
/// - `batch-<stamp>-<id>.jsonl`: a sealed queue waiting to be sent. Sealing
///   is a rename, so the writer's next event starts a new queue.
/// - `sending-<stamp>-<id>.jsonl`: a batch one upload has claimed, again by
///   rename, so the app and the extension never send the same batch. A
///   claim older than ``staleClaim`` belongs to an upload that died, and is
///   claimed again.
///
/// A batch that fails to send goes back to `batch-` for the next attempt.
struct DiagnosticsUploader: Sendable {

    enum Outcome: Sendable {
        case sent
        /// The server refused the chunk outright; resending would not help.
        case rejected
        /// Network trouble or a server error; try again later.
        case failed
    }

    typealias Sender = @Sendable (_ body: Data) async -> Outcome

    let directory: URL
    var send: Sender = DiagnosticsUploader.post

    /// Largest request body.
    static let chunkLimit = 256 * 1024
    /// Past this, the oldest batches are deleted unsent.
    static let directoryLimit: Int64 = 4 * 1024 * 1024
    static let staleClaim: TimeInterval = 5 * 60
    /// Batches sent per flush, so one flush stays short.
    static let batchesPerFlush = 10

    private static let session = URLSession(configuration: .ephemeral)

    func flush() async {
        sealQueues()
        // A writer that opened a queue just before it was sealed finishes its line.
        try? await Task.sleep(for: .milliseconds(200))
        trim()

        for name in claimable().prefix(Self.batchesPerFlush) {
            let batch = directory.appendingPathComponent(name)
            let claimed = directory.appendingPathComponent("sending-" + Self.suffix(of: name))
            guard (try? FileManager.default.moveItem(at: batch, to: claimed)) != nil else { continue }
            // The claim's age is measured from now.
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: claimed.path)

            guard await upload(claimed) else {
                // Unreachable: keep the rest for next time.
                let retry = directory.appendingPathComponent("batch-" + Self.suffix(of: name))
                try? FileManager.default.moveItem(at: claimed, to: retry)
                return
            }
        }
    }

    // MARK: - Files

    private func names() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    }

    private func sealQueues() {
        for name in names() where name.hasPrefix("events-") && name.hasSuffix(".jsonl") {
            let queue = directory.appendingPathComponent(name)
            guard size(of: queue) > 0 else { continue }
            let sealed = directory.appendingPathComponent("batch-\(Self.stamp())-\(UUID().uuidString).jsonl")
            try? FileManager.default.moveItem(at: queue, to: sealed)
        }
    }

    /// Waiting batches and abandoned claims, oldest first.
    private func claimable() -> [String] {
        names()
            .filter { name in
                if name.hasPrefix("batch-") { return true }
                guard name.hasPrefix("sending-") else { return false }
                let modified = (try? FileManager.default.attributesOfItem(
                    atPath: directory.appendingPathComponent(name).path
                ))?[.modificationDate] as? Date
                return modified.map { Date().timeIntervalSince($0) > Self.staleClaim } ?? true
            }
            .sorted { Self.suffix(of: $0) < Self.suffix(of: $1) }
    }

    /// Deletes the oldest batches while the directory is over its limit.
    private func trim() {
        let batches = names()
            .filter { $0.hasPrefix("batch-") }
            .sorted { Self.suffix(of: $0) < Self.suffix(of: $1) }
        var total = names().reduce(Int64(0)) { $0 + size(of: directory.appendingPathComponent($1)) }
        for name in batches where total > Self.directoryLimit {
            let url = directory.appendingPathComponent(name)
            total -= size(of: url)
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func size(of url: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// The name without its state prefix: `<stamp>-<id>.jsonl`, which sorts by age.
    private static func suffix(of name: String) -> String {
        for prefix in ["batch-", "sending-"] where name.hasPrefix(prefix) {
            return String(name.dropFirst(prefix.count))
        }
        return name
    }

    private static func stamp() -> String {
        String(format: "%015llu", UInt64(Date().timeIntervalSince1970 * 1_000))
    }

    // MARK: - Sending

    /// Sends a claimed batch in chunks. Returns `false`, having rewritten the
    /// file to hold only what is left, if the server could not be reached.
    private func upload(_ claimed: URL) async -> Bool {
        guard let data = try? Data(contentsOf: claimed) else {
            try? FileManager.default.removeItem(at: claimed)
            return true
        }

        var remaining = data.split(separator: 0x0A, omittingEmptySubsequences: true)[...]
        while !remaining.isEmpty {
            var chunk: [Data] = []
            var bytes = 0
            while let line = remaining.first, chunk.isEmpty || bytes + line.count + 1 <= Self.chunkLimit {
                chunk.append(line)
                bytes += line.count + 1
                remaining = remaining.dropFirst()
            }

            switch await send(Self.body(for: chunk)) {
            case .sent, .rejected:
                continue
            case .failed:
                // Put the unsent chunk back in front of the rest.
                var rest = Data()
                for line in chunk + remaining {
                    rest.append(line)
                    rest.append(0x0A)
                }
                try? rest.write(to: claimed, options: .atomic)
                return false
            }
        }

        try? FileManager.default.removeItem(at: claimed)
        return true
    }

    static func body(for lines: [Data]) -> Data {
        var body = Data("{\"events\":[".utf8)
        for (index, line) in lines.enumerated() {
            if index > 0 { body.append(0x2C) }
            body.append(line)
        }
        body.append(contentsOf: Array("]}".utf8))
        return body
    }

    /// Never logs through ``BideLog``: a failed upload would queue an event
    /// about itself on every attempt.
    private static let post: Sender = { body in
        var request = URLRequest(url: BideDiagnostics.endpoint, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(BideDiagnostics.ingestToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = body

        do {
            let (_, response) = try await DiagnosticsUploader.session.data(for: request)
            switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
            case 200..<300: return .sent
            case 408, 429: return .failed
            case 400..<500: return .rejected
            default: return .failed
            }
        } catch {
            return .failed
        }
    }
}
