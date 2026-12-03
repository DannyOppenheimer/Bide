import XCTest
@testable import BideKit

final class FlightNumberTests: XCTestCase {

    func testAcceptsWhatPeopleType() throws {
        XCTAssertEqual(FlightNumber("ua 123")?.rawValue, "UA123")
        XCTAssertEqual(FlightNumber(" UA-123 ")?.rawValue, "UA123")
        XCTAssertEqual(FlightNumber("b6 915")?.rawValue, "B6915")
        XCTAssertEqual(FlightNumber("BAW286")?.rawValue, "BAW286")
    }

    func testRefusesWhatIsNotAFlightNumber() {
        for text in ["", "UA", "123456", "UA12345", "U 1", "hello"] {
            XCTAssertNil(FlightNumber(text), text)
        }
    }

    func testDisplaysTheAirlineApartFromTheNumber() {
        XCTAssertEqual(FlightNumber("UA123")?.displayName, "UA 123")
        XCTAssertEqual(FlightNumber("B6915")?.displayName, "B6 915")
        XCTAssertEqual(FlightNumber("BAW286")?.displayName, "BAW 286")
    }
}

final class FlightDayTests: XCTestCase {

    func testRoundTripsThroughTheDatabaseFormat() {
        let day = FlightDay(year: 2026, month: 3, day: 7)
        XCTAssertEqual(day.string, "2026-03-07")
        XCTAssertEqual(FlightDay(string: "2026-03-07"), day)
        XCTAssertNil(FlightDay(string: "2026-13-01"))
    }

    func testOrdersByDate() {
        XCTAssertLessThan(FlightDay(year: 2026, month: 12, day: 31), FlightDay(year: 2027, month: 1, day: 1))
    }

    func testADraftDepartsOnTheMeetupDayUnlessToldOtherwise() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let meetup = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 18)))

        var draft = FlightDraft(number: "ua123")
        XCTAssertEqual(draft.plan(meetingAt: meetup, calendar: calendar)?.day, FlightDay(year: 2026, month: 12, day: 5))

        draft.departureDate = calendar.date(byAdding: .day, value: -1, to: meetup)
        XCTAssertEqual(draft.plan(meetingAt: meetup, calendar: calendar)?.day, FlightDay(year: 2026, month: 12, day: 4))

        draft.number = "nope"
        XCTAssertNil(draft.plan(meetingAt: meetup, calendar: calendar))
    }

    func testAFlyingDraftNeedsAFlightNumber() {
        var draft = BidePlanDraft(destination: Destination(name: "Pier 39", latitude: 37.8, longitude: -122.4))
        draft.mode = .flying
        XCTAssertFalse(draft.isComplete)
        draft.flight.number = "UA 123"
        XCTAssertTrue(draft.isComplete)
        XCTAssertEqual(draft.flightPlan?.number.rawValue, "UA123")
        draft.mode = .driving
        XCTAssertNil(draft.flightPlan, "a flight only goes with the flying mode")
    }
}

final class FlightTimingTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_786_000_000)

    func testTheExitCountsBagsAndCustoms() {
        XCTAssertEqual(FlightTimings.exit(checkedBag: false, international: false), 15 * 60)
        XCTAssertEqual(FlightTimings.exit(checkedBag: true, international: false), 35 * 60)
        XCTAssertEqual(FlightTimings.exit(checkedBag: true, international: true), 65 * 60)
        XCTAssertEqual(FlightTimings.egress(checkedBag: false, international: false, trip: 25 * 60), 40 * 60)
        XCTAssertEqual(FlightTimings.egress(checkedBag: false, international: false, trip: nil), 15 * 60)
    }

    func testLeaveForTheAirportEarlyEnough() {
        let departure = now.addingTimeInterval(5 * 3600)
        XCTAssertEqual(
            FlightTimings.leaveForAirport(departingAt: departure, international: false, travelTime: 30 * 60),
            departure.addingTimeInterval(-2.5 * 3600)
        )
        XCTAssertEqual(
            FlightTimings.leaveForAirport(departingAt: departure, international: true, travelTime: 30 * 60),
            departure.addingTimeInterval(-3.5 * 3600)
        )
    }

    func testNobodyLeavesTheAirportBeforeTheExitAllowance() {
        let gate = now
        // Just landed: the trip starts once they are through.
        XCTAssertEqual(
            FlightTimings.arrival(gateArrival: gate, exit: 15 * 60, tripFromHere: 20 * 60, now: now),
            now.addingTimeInterval(35 * 60)
        )
        // Long since through: the trip is all that is left.
        let later = now.addingTimeInterval(40 * 60)
        XCTAssertEqual(
            FlightTimings.arrival(gateArrival: gate, exit: 15 * 60, tripFromHere: 10 * 60, now: later),
            later.addingTimeInterval(10 * 60)
        )
    }
}

final class FlightLegTests: XCTestCase {

    private func flight(
        _ status: FlightStatus?,
        access: TravelMode? = .driving,
        egress: TravelMode? = .transit,
        from: String? = "JFK"
    ) -> ParticipantFlight {
        ParticipantFlight(
            plan: FlightPlan(
                number: FlightNumber("UA123")!,
                day: FlightDay(year: 2026, month: 12, day: 3),
                accessMode: access,
                egressMode: egress
            ),
            progress: status.map { FlightProgress(status: $0, from: from, to: "SFO") }
        )
    }

    func testTracksTheTripToTheAirportBeforeTheFlight() {
        XCTAssertEqual(FlightLeg(flight(.scheduled)), .toAirport(.driving))
        XCTAssertEqual(FlightLeg(flight(.scheduled, access: nil)), .none, "already at the airport")
        XCTAssertEqual(FlightLeg(flight(nil)), .none, "the airport isn't known until the flight is found")
        XCTAssertEqual(FlightLeg(flight(.notFound)), .none)
    }

    func testTracksNothingInTheAir() {
        XCTAssertEqual(FlightLeg(flight(.departed)), .inFlight)
        XCTAssertEqual(FlightLeg(flight(.airborne)), .inFlight)
        XCTAssertNil(FlightLeg.inFlight.groundMode)
    }

    func testTracksTheTripFromTheAirportOnceLanded() {
        XCTAssertEqual(FlightLeg(flight(.landed)), .fromAirport(.transit))
        XCTAssertEqual(FlightLeg(flight(.arrived)), .fromAirport(.transit))
        XCTAssertEqual(FlightLeg(flight(.arrived, egress: nil)), .fromAirport(.walking), "destination at the airport")
    }

    func testStopsForAFlightThatWillNotArrive() {
        XCTAssertEqual(FlightLeg(flight(.cancelled)), .none)
        XCTAssertEqual(FlightLeg(flight(.diverted)), .none)
    }
}

final class FlyingParticipantTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_786_000_000)
    private let flyer = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private let friend = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!

    private func flight(_ status: FlightStatus, day: FlightDay? = nil, lateBy late: TimeInterval = 0) -> ParticipantFlight {
        let arrives = now.addingTimeInterval(3 * 3600)
        return ParticipantFlight(
            plan: FlightPlan(
                number: FlightNumber("UA123")!,
                day: day ?? FlightDay(now),
                accessMode: .driving,
                egressMode: .driving
            ),
            progress: FlightProgress(
                status: status,
                from: "JFK",
                to: "SFO",
                departsAt: now.addingTimeInterval(5 * 3600),
                departsScheduledAt: now.addingTimeInterval(5 * 3600),
                arrivesAt: arrives.addingTimeInterval(late),
                arrivesScheduledAt: arrives
            )
        )
    }

    private func flying(
        _ flight: ParticipantFlight?,
        eta: Date? = nil,
        updatedAt: Date? = nil,
        leftAt: Date? = nil
    ) -> Participant {
        Participant(
            userID: flyer,
            displayName: "Sam",
            mode: .flying,
            etaTimestamp: eta,
            baselineETA: eta,
            leftAt: leftAt,
            status: .accepted,
            updatedAt: updatedAt ?? now,
            flight: flight
        )
    }

    private func bide(_ participants: [Participant], scheduledFor: Date?, style: ArrivalStyle = .onTime) -> BideState {
        BideState(
            bideID: UUID(),
            destinationName: "Pier 39",
            lat: 37.8087,
            lng: -122.4098,
            scheduledFor: scheduledFor,
            arrivalStyle: style,
            createdAt: now.addingTimeInterval(-3600),
            createdBy: flyer,
            participants: participants
        )
    }

    // MARK: Arrival

    func testAFlightFixesTheArrivalBeforeTheyLeaveHome() {
        let eta = now.addingTimeInterval(4 * 3600)
        let sam = flying(flight(.scheduled), eta: eta)
        XCTAssertFalse(sam.hasLeft)
        XCTAssertTrue(sam.hasFixedArrival)
        XCTAssertEqual(sam.arrival(now: now), eta)
        XCTAssertEqual(sam.arrival(now: now.addingTimeInterval(600)), eta, "does not drift with the clock")
        XCTAssertEqual(sam.remainingTravel(now: now), 4 * 3600)
    }

    func testAFlightBeingLookedUpHasNoArrivalYet() {
        let sam = flying(flight(.pending))
        XCTAssertFalse(sam.hasFixedArrival)
        XCTAssertNil(sam.arrival(now: now))
        XCTAssertEqual(BideFormat.participantStatus(sam, now: now), "UA 123")
    }

    // MARK: Planning around a flight

    func testFriendsTimeTheirDepartureFromTheFlight() {
        let eta = now.addingTimeInterval(4 * 3600)
        let friendRow = Participant(userID: friend, mode: .driving, status: .accepted, updatedAt: now)
        let state = bide([flying(flight(.airborne), eta: eta), friendRow], scheduledFor: nil, style: .together)

        let plan = BidePlanner.plan(for: state, me: friend, myTravelTime: 30 * 60, now: now)

        XCTAssertFalse(plan.isHeldBack, "nobody waits for someone in the air to 'leave'")
        XCTAssertEqual(plan.targetArrival, eta)
        XCTAssertEqual(plan.departure, eta.addingTimeInterval(-30 * 60))
    }

    func testTheFlyerIsToldWhenToLeaveForTheAirport() {
        let departure = now.addingTimeInterval(5 * 3600)
        let state = bide([flying(flight(.scheduled), eta: now.addingTimeInterval(9 * 3600))], scheduledFor: nil)

        let plan = BidePlanner.plan(for: state, me: flyer, myTravelTime: 40 * 60, now: now)

        XCTAssertEqual(plan.departure, departure.addingTimeInterval(-2 * 3600 - 40 * 60))
        XCTAssertEqual(
            BidePlanner.headline(for: plan, state: state, me: flyer, now: now),
            BideFormat.leavePhrase(at: departure.addingTimeInterval(-2 * 3600 - 40 * 60), now: now, toward: "JFK")
        )
        XCTAssertTrue(BideFormat.leavePhrase(at: now.addingTimeInterval(20 * 60), now: now, toward: "JFK")
            .hasPrefix("Leave for JFK in"))
    }

    func testTheFlyerSeesTheirFlightInTheAir() {
        let state = bide([flying(flight(.airborne), eta: now.addingTimeInterval(4 * 3600))], scheduledFor: nil)
        let plan = BidePlanner.plan(for: state, me: flyer, myTravelTime: nil, now: now)

        XCTAssertTrue(plan.hasDeparted)
        XCTAssertNil(plan.departure)
        XCTAssertTrue(BidePlanner.headline(for: plan, state: state, me: flyer, now: now).hasPrefix("In the air"))
    }

    func testEveryoneElseSeesHowLateTheFlightIs() {
        XCTAssertEqual(BideFormat.flightNote(flight(.scheduled, lateBy: 25 * 60)), "UA 123 · 25 min late")
        XCTAssertEqual(BideFormat.flightNote(flight(.scheduled, lateBy: 5 * 60)), "UA 123 · on time")
        XCTAssertEqual(BideFormat.flightNote(flight(.cancelled)), "UA 123 cancelled")
    }

    // MARK: Keeping the bide alive

    func testADelayedFlightKeepsTheBidePastItsLifetime() {
        // Due seven hours ago, the flight is still in the air, and the row
        // was last written a day and a half ago.
        let sam = flying(flight(.airborne), eta: now.addingTimeInterval(3600), updatedAt: now.addingTimeInterval(-36 * 3600))
        let state = bide([sam], scheduledFor: now.addingTimeInterval(-7 * 3600))
        XCTAssertFalse(state.isExpired(now: now))
    }

    func testAFlightLongGoneDoesNot() {
        let oldDay = FlightDay(now.addingTimeInterval(-3 * 24 * 3600))
        let sam = flying(flight(.landed, day: oldDay), updatedAt: now.addingTimeInterval(-3 * 24 * 3600))
        let state = bide([sam], scheduledFor: now.addingTimeInterval(-3 * 24 * 3600))
        XCTAssertTrue(state.isExpired(now: now))
    }

    func testATravellerHeardFromRecentlyKeepsTheBideAlive() {
        let driving = Participant(
            userID: friend,
            mode: .driving,
            leftAt: now.addingTimeInterval(-8 * 3600),
            status: .accepted,
            updatedAt: now.addingTimeInterval(-5 * 60)
        )
        let state = bide([driving], scheduledFor: now.addingTimeInterval(-7 * 3600))
        XCTAssertFalse(state.isExpired(now: now))
        XCTAssertTrue(state.isExpired(now: now.addingTimeInterval(BideState.activityWindow)))
    }

    func testSomeoneWhoNeverSetOffDoesNot() {
        let idle = Participant(userID: friend, mode: .driving, status: .accepted, updatedAt: now)
        let state = bide([idle], scheduledFor: now.addingTimeInterval(-7 * 3600))
        XCTAssertTrue(state.isExpired(now: now))
    }
}
