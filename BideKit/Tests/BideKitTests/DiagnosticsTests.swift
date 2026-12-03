import XCTest
@testable import BideKit

/// The diagnostics queue: what may be stored, and how batches reach the server.
final class DiagnosticsTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("bide-diagnostics-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    // MARK: - Redaction

    func testLocationKeysAreDropped() {
        let kept = DiagnosticsCenter.redact([
            "lat": "40.7",
            "destLng": "-73.9",
            "user_location": "x",
            "destination_name": "Joe's",
            "flight_number": "UA123",
            "tile_url": "https://trybide.app/trip?id=1",
            "screen": "compose",
            "style": "compact",
        ])
        XCTAssertEqual(kept, ["screen": "compose", "style": "compact"])
    }

    func testValuesCarryingCoordinatesAreDropped() {
        let kept = DiagnosticsCenter.redact(["link": "https://trybide.app/trip?lat=40.7&lng=-73.9"])
        XCTAssertTrue(kept.isEmpty)
    }

    func testOrdinaryWordsContainingLatAreKept() {
        let kept = DiagnosticsCenter.redact(["platform": "iOS", "latency_ms": "12", "translated": "yes"])
        XCTAssertEqual(kept.count, 3)
    }

    func testLongValuesAreClipped() {
        let kept = DiagnosticsCenter.redact(["detail": String(repeating: "a", count: 5_000)])
        XCTAssertEqual(kept["detail"]?.count, 2_001)
    }

    // MARK: - Wire format

    func testEventEncodesWithShortKeys() throws {
        let event = BideLogEvent(
            time: Date(timeIntervalSince1970: 1),
            level: .notice,
            process: .messages,
            category: "lifecycle",
            message: "willBecomeActive",
            meta: ["style": "compact"],
            launch: UUID(),
            sequence: 3,
            install: UUID(),
            build: "1.0.0 (7)",
            os: "iOS 26.1",
            device: "iPhone17,1"
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoder.encode(event)) as? [String: Any]
        )
        XCTAssertEqual(object["t"] as? Double, 1_000)
        XCTAssertEqual(object["lvl"] as? String, "notice")
        XCTAssertEqual(object["proc"] as? String, "messages")
        XCTAssertEqual(object["seq"] as? Int, 3)
    }

    func testBodyWrapsLinesInAnEventsArray() throws {
        let body = DiagnosticsUploader.body(for: [Data(#"{"a":1}"#.utf8), Data(#"{"b":2}"#.utf8)])
        XCTAssertEqual(String(decoding: body, as: UTF8.self), #"{"events":[{"a":1},{"b":2}]}"#)
    }

    // MARK: - Uploading

    func testFlushSendsQueuedEventsAndEmptiesTheDirectory() async throws {
        try queue(lines: 3, for: .messages)
        let sent = Recorder()
        let uploader = DiagnosticsUploader(directory: directory) { body in
            await sent.add(body)
            return .sent
        }

        await uploader.flush()

        let bodies = await sent.bodies
        XCTAssertEqual(bodies.count, 1)
        let events = try XCTUnwrap(
            (JSONSerialization.jsonObject(with: bodies[0]) as? [String: Any])?["events"] as? [Any]
        )
        XCTAssertEqual(events.count, 3)
        XCTAssertEqual(try contents(), [])
    }

    func testFailedUploadKeepsTheBatchForNextTime() async throws {
        try queue(lines: 2, for: .app)
        let failing = DiagnosticsUploader(directory: directory) { _ in .failed }

        await failing.flush()

        let left = try contents()
        XCTAssertEqual(left.count, 1)
        XCTAssertTrue(left[0].hasPrefix("batch-"))

        let sent = Recorder()
        let working = DiagnosticsUploader(directory: directory) { body in
            await sent.add(body)
            return .sent
        }
        await working.flush()
        let bodies = await sent.bodies
        XCTAssertEqual(bodies.count, 1)
        XCTAssertEqual(try contents(), [])
    }

    func testRejectedChunksAreDropped() async throws {
        try queue(lines: 2, for: .app)
        let rejecting = DiagnosticsUploader(directory: directory) { _ in .rejected }

        await rejecting.flush()

        XCTAssertEqual(try contents(), [])
    }

    func testLargeBatchesAreSentInChunks() async throws {
        let line = String(repeating: "x", count: 100 * 1024)
        try queue(lines: 5, for: .app, payload: line)
        let sent = Recorder()
        let uploader = DiagnosticsUploader(directory: directory) { body in
            await sent.add(body)
            return .sent
        }

        await uploader.flush()

        let bodies = await sent.bodies
        XCTAssertGreaterThan(bodies.count, 1)
        XCTAssertTrue(bodies.allSatisfy { $0.count <= DiagnosticsUploader.chunkLimit + 32 })
    }

    // MARK: - Helpers

    private actor Recorder {
        private(set) var bodies: [Data] = []
        func add(_ body: Data) { bodies.append(body) }
    }

    private func queue(lines: Int, for process: BideProcess, payload: String = "x") throws {
        let text = (0..<lines)
            .map { #"{"seq":\#($0),"msg":"\#(payload)"}"# }
            .joined(separator: "\n") + "\n"
        try Data(text.utf8).write(to: DiagnosticsCenter.queueURL(in: directory, for: process))
    }

    private func contents() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
    }
}
