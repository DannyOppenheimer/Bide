import XCTest
@testable import BideKit

/// Changing an invitation before anyone answers keeps its bide ID and replaces
/// its tile; these cover the state that keeps the versions apart.
final class InviteChangeTests: XCTestCase {

    private var suiteName = ""
    private var defaults = UserDefaults.standard

    override func setUp() {
        super.setUp()
        suiteName = "bide.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName) ?? .standard
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private let bideID = UUID()
    private let scheduled = Date().addingTimeInterval(3600)

    private func original() -> BideInvite {
        BideInvite(bideID: bideID, destinationName: "Nats Park", lat: 38.873, lng: -77.007, scheduledFor: scheduled)
    }

    private func changed() -> BideInvite {
        BideInvite(bideID: bideID, destinationName: "Navy Yard", lat: 38.876, lng: -77.003, scheduledFor: scheduled)
    }

    // MARK: Local answers

    func testAnAnswerAppliesToTheVersionItWasGivenTo() {
        let store = LocalBideStore(defaults: defaults)
        store.record(LocalAnswer(status: .declined, mode: .walking, invite: original()), for: bideID)

        XCTAssertEqual(store.answer(to: original())?.status, .declined)
        XCTAssertNil(store.answer(to: changed()), "a changed plan is asked again")
    }

    func testAnAnswerRecordedBeforeVersionsAppliesToEveryVersion() throws {
        // The shape LocalAnswer had before it stored the invitation.
        let legacy = #"{"status":"accepted","mode":"walking","answeredAt":0}"#
        let answer = try JSONDecoder().decode(LocalAnswer.self, from: Data(legacy.utf8))

        XCTAssertNil(answer.invite)
        XCTAssertTrue(answer.applies(to: original()))
        XCTAssertTrue(answer.applies(to: changed()))
    }

    // MARK: Pending invitations

    func testAChangeReplacesThePendingInvitationAndIsMarkedRevised() {
        let store = PendingInviteStore(defaults: defaults)
        store.add(PendingInvite(invite: original(), mode: .walking))
        XCTAssertEqual(store.invite(bideID)?.isRevised, false)

        store.add(PendingInvite(invite: changed(), mode: .driving, revisedAt: Date()))

        XCTAssertEqual(store.all().count, 1)
        XCTAssertEqual(store.invite(bideID)?.invite.destinationName, "Navy Yard")
        XCTAssertEqual(store.invite(bideID)?.mode, .driving)
        XCTAssertEqual(store.invite(bideID)?.isRevised, true)
    }

    func testAPendingInvitationStoredBeforeRevisionsStillDecodes() throws {
        let encoder = JSONEncoder()
        let invite = try JSONSerialization.jsonObject(with: encoder.encode(original()))
        let legacy: [[String: Any]] = [[
            "invite": invite,
            "mode": "walking",
            "stagedAt": Date().timeIntervalSinceReferenceDate,
        ]]
        defaults.set(try JSONSerialization.data(withJSONObject: legacy), forKey: "bide.pendingInvites")

        let stored = PendingInviteStore(defaults: defaults).invite(bideID)
        XCTAssertNotNil(stored)
        XCTAssertEqual(stored?.isRevised, false)
    }

    func testAClaimedInvitationIsNoLongerUnanswered() {
        let store = PendingInviteStore(defaults: defaults)
        store.add(PendingInvite(invite: original(), mode: .walking))
        store.remove(bideID)
        XCTAssertNil(store.invite(bideID))
    }

    // MARK: Bringing a bide up to date

    private func state(for invite: BideInvite) -> BideState {
        BideState(
            bideID: invite.bideID,
            destinationName: invite.destinationName,
            lat: invite.lat,
            lng: invite.lng,
            scheduledFor: invite.scheduledFor,
            createdAt: invite.createdAt,
            createdBy: UUID(),
            participants: []
        )
    }

    func testABideMatchesTheInvitationItWasCreatedFrom() {
        XCTAssertTrue(state(for: original()).matches(original()))
    }

    func testABideCreatedFromAnEarlierVersionDoesNotMatchTheChange() {
        XCTAssertFalse(state(for: original()).matches(changed()))
    }

    func testAChangedTimeDoesNotMatch() {
        let later = BideInvite(
            bideID: bideID,
            destinationName: "Nats Park",
            lat: 38.873,
            lng: -77.007,
            scheduledFor: scheduled.addingTimeInterval(1800)
        )
        XCTAssertFalse(state(for: original()).matches(later))

        let asap = BideInvite(bideID: bideID, destinationName: "Nats Park", lat: 38.873, lng: -77.007)
        XCTAssertFalse(state(for: original()).matches(asap))
    }
}
