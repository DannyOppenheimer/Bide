import Foundation

/// The current timing instructions for one participant.
public struct BidePlan: Equatable, Sendable {

    /// Shared target arrival time.
    public let targetArrival: Date?
    /// Local departure time, or `nil` while unavailable or held back.
    public let departure: Date?
    /// Whether this participant must wait for the longest traveller to leave.
    public let isHeldBack: Bool
    /// The participant whose departure currently gates this plan.
    public let waitingOn: Participant?
    /// Whether `waitingOn` has yet to report a journey at all, as opposed to
    /// having a longer one and not having left.
    public let isWaitingForEstimate: Bool
    /// Most recent travel-time estimate for this participant.
    public let travelTime: TimeInterval?
    /// Expected arrival. Before departure, this remains relative to the current time.
    public let arrival: Date?
    /// Whether the participant has left the departure area.
    public let hasDeparted: Bool
    /// Whether the participant has arrived.
    public let hasArrived: Bool

    public init(
        targetArrival: Date?,
        departure: Date?,
        isHeldBack: Bool = false,
        waitingOn: Participant? = nil,
        isWaitingForEstimate: Bool = false,
        travelTime: TimeInterval? = nil,
        arrival: Date? = nil,
        hasDeparted: Bool = false,
        hasArrived: Bool = false
    ) {
        self.targetArrival = targetArrival
        self.departure = departure
        self.isHeldBack = isHeldBack
        self.waitingOn = waitingOn
        self.isWaitingForEstimate = isWaitingForEstimate
        self.travelTime = travelTime
        self.arrival = arrival
        self.hasDeparted = hasDeparted
        self.hasArrived = hasArrived
    }
}

/// Calculates one participant's departure and arrival plan from shared state.
/// An available ETA does not imply departure; movement is tracked separately.
public enum BidePlanner {

    /// Journeys this close count as the same length. Phones setting off from
    /// one place never measure exactly alike, and holding one back for the
    /// other's few seconds would tell people side by side to leave apart.
    public static let sameJourneyTolerance: TimeInterval = 2 * 60

    /// - Parameters:
    ///   - myTravelTime: Current on-device travel estimate, if available. For
    ///     someone flying, the trip to the departure airport.
    ///   - hasDeparted: Local departure state, which may be newer than the server value.
    ///   - flightIsInternational: Whether the local user's flight crosses a
    ///     border, which sets how early to be at the airport.
    public static func plan(
        for state: BideState,
        me: UUID,
        myTravelTime: TimeInterval?,
        hasDeparted: Bool = false,
        flightIsInternational: Bool = false,
        now: Date = Date()
    ) -> BidePlan {
        let mine = state.participant(me)
        let departed = hasDeparted || mine?.hasLeft == true
        let hasArrived = mine?.status == .arrived

        if let mine, mine.mode == .flying {
            return flyingPlan(
                for: state,
                mine: mine,
                accessTravelTime: myTravelTime,
                hasDeparted: departed,
                international: flightIsInternational,
                now: now
            )
        }

        // After departure the server ETA is fixed; before departure it moves with `now`.
        let myArrival: Date?
        if departed, let eta = mine?.etaTimestamp {
            myArrival = eta
        } else {
            myArrival = myTravelTime.map { now.addingTimeInterval($0) }
        }

        let others = state.participants(besides: me).filter { $0.status.isTravelling }

        // Use the scheduled time, or derive an ASAP target from the longest journey.
        let longestOtherJourney = others
            .compactMap { $0.arrival(now: now)?.timeIntervalSince(now) }
            .max()
        let target: Date?
        if let scheduled = state.scheduledFor {
            target = scheduled
        } else if let longest = max(longestOtherJourney, myTravelTime) {
            target = now.addingTimeInterval(longest)
        } else {
            target = nil
        }

        let departure = zip(target, myTravelTime).map { $0.addingTimeInterval(-$1) }

        func plan(
            targetArrival: Date?,
            departure: Date?,
            isHeldBack: Bool = false,
            waitingOn: Participant? = nil,
            isWaitingForEstimate: Bool = false
        ) -> BidePlan {
            BidePlan(
                targetArrival: targetArrival,
                departure: departure,
                isHeldBack: isHeldBack,
                waitingOn: waitingOn,
                isWaitingForEstimate: isWaitingForEstimate,
                travelTime: myTravelTime,
                arrival: myArrival,
                hasDeparted: departed,
                hasArrived: hasArrived
            )
        }

        guard state.arrivalStyle == .together else {
            return plan(targetArrival: target, departure: departure)
        }

        // MARK: Arrive together
        // Hold departures until every traveller has an estimate and the longest
        // traveller leaves. Their projected arrival then becomes the shared target.
        if let unestimated = others.first(where: { $0.arrival(now: now) == nil }) {
            return plan(
                targetArrival: target,
                departure: nil,
                isHeldBack: !departed,
                waitingOn: unestimated,
                isWaitingForEstimate: true
            )
        }

        guard
            let furthest = others.max(by: { lhs, rhs in
                (lhs.arrival(now: now) ?? .distantPast) < (rhs.arrival(now: now) ?? .distantPast)
            }),
            let furthestArrival = furthest.arrival(now: now)
        else {
            // With no other traveller, use the ordinary departure plan.
            return plan(targetArrival: target, departure: departure)
        }

        // A flight's arrival is as fixed as a departed traveller's.
        guard furthest.hasFixedArrival else {
            // The local participant leads if their journey is as long, or close
            // enough to be the same one. Then everyone that close leaves at the
            // longest journey's time, together rather than a minute apart.
            if let myArrival, myArrival >= furthestArrival.addingTimeInterval(-Self.sameJourneyTolerance) {
                let longest = Swift.max(myTravelTime ?? 0, furthest.journey ?? 0)
                return plan(
                    targetArrival: target,
                    departure: target.map { $0.addingTimeInterval(-longest) }
                )
            }
            return plan(
                targetArrival: target,
                departure: nil,
                isHeldBack: !departed,
                waitingOn: furthest
            )
        }

        // Work each departure backward from the longest traveller's projected arrival.
        return plan(
            targetArrival: furthestArrival,
            departure: myTravelTime.map { furthestArrival.addingTimeInterval(-$0) }
        )
    }

    /// The plan of someone flying. The flight fixes their arrival, so the only
    /// departure to time is the one for the airport: early enough to be there
    /// the recommended time before the flight, given the trip the phone measured.
    private static func flyingPlan(
        for state: BideState,
        mine: Participant,
        accessTravelTime: TimeInterval?,
        hasDeparted: Bool,
        international: Bool,
        now: Date
    ) -> BidePlan {
        let flight = mine.flight
        var leave: Date?
        if let flight, case .toAirport = FlightLeg(flight), !hasDeparted,
           let departure = flight.progress?.departsScheduledAt ?? flight.progress?.departsAt,
           let accessTravelTime {
            leave = FlightTimings.leaveForAirport(
                departingAt: departure,
                international: international,
                travelTime: accessTravelTime
            )
        }
        let isFlying: Bool
        switch flight?.status {
        case .departed?, .airborne?, .landed?, .arrived?: isFlying = true
        default: isFlying = false
        }
        return BidePlan(
            targetArrival: state.scheduledFor ?? mine.etaTimestamp,
            departure: leave,
            travelTime: mine.etaTimestamp.map { Swift.max(0, $0.timeIntervalSince(now)) },
            arrival: mine.etaTimestamp,
            hasDeparted: hasDeparted || isFlying,
            hasArrived: mine.status == .arrived
        )
    }

    /// Builds a watcher headline about the traveller instead of the local user.
    public static func watcherHeadline(for state: BideState, now: Date = Date()) -> String {
        guard let traveller = state.travellers.first ?? state.roster.first else {
            // The card remains visible until the next refresh removes it.
            return "Nobody is going any more"
        }

        let who = BideFormat.name(traveller)
        switch traveller.status {
        case .arrived: return "\(who) is there"
        case .declined, .watching, .invited: return "\(who) hasn't set off"
        case .accepted:
            if let flight = traveller.flight {
                switch flight.status {
                case .cancelled: return "\(who)'s flight was cancelled"
                case .diverted: return "\(who)'s flight was diverted"
                case .departed, .airborne:
                    if let eta = traveller.etaTimestamp { return "\(who) is in the air · there by \(BideFormat.time(eta))" }
                    return "\(who) is in the air"
                default:
                    if let eta = traveller.etaTimestamp { return "\(who) arrives at \(BideFormat.time(eta))" }
                }
            }
            guard traveller.hasLeft else { return "\(who) hasn't left yet" }
            guard let arrival = traveller.arrival(now: now) else { return "\(who) is on the way" }
            return "\(who) arrives at \(BideFormat.time(arrival))"
        }
    }

    /// Builds the primary status line shared by cards, tiles, and Live Activities.
    /// - Parameter me: The local user, to word a bide nobody else has joined.
    public static func headline(
        for plan: BidePlan,
        state: BideState,
        me: UUID? = nil,
        now: Date = Date()
    ) -> String {
        if state.isComplete { return "Everyone's here" }
        if plan.hasArrived { return "You're here" }
        if let mine = me.flatMap(state.participant), mine.mode == .flying, let flight = mine.flight {
            return BideFormat.flightHeadline(flight, plan: plan, eta: mine.etaTimestamp, now: now)
        }
        // Departure instructions are no longer relevant once travel begins.
        if plan.hasDeparted { return "On the way" }

        // A shared bide exists from the moment it is sent; until somebody else
        // is going there is nobody to time a departure against.
        if !state.isSolo, state.travellers.count < 2, !state.isAwaitingAnswers {
            if state.participants.contains(where: { $0.status == .declined }) {
                return "Nobody else can make it"
            }
            return me == nil || me == state.createdBy ? "Waiting for replies" : "Waiting for everyone to join"
        }

        if plan.isHeldBack, let waitingOn = plan.waitingOn {
            let who = BideFormat.name(waitingOn)
            return plan.isWaitingForEstimate ? "Waiting for \(who)'s ETA" : "Waiting for \(who) to leave"
        }
        if let departure = plan.departure {
            return BideFormat.leavePhrase(at: departure, now: now)
        }
        if state.isAwaitingAnswers {
            return "Waiting for everyone to answer"
        }
        // No estimate is available yet.
        if state.isSolo { return "Working out when to leave" }
        // The destination is already displayed beside this status.
        return "Nobody has set off yet"
    }

    /// Returns the greater available value without treating `nil` as zero.
    private static func max(_ lhs: TimeInterval?, _ rhs: TimeInterval?) -> TimeInterval? {
        switch (lhs, rhs) {
        case (let lhs?, let rhs?): Swift.max(lhs, rhs)
        case (let lhs?, nil): lhs
        case (nil, let rhs?): rhs
        case (nil, nil): nil
        }
    }
}

/// Combines two optional values only when both are present.
private func zip<A, B>(_ lhs: A?, _ rhs: B?) -> (A, B)? {
    guard let lhs, let rhs else { return nil }
    return (lhs, rhs)
}
