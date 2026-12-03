import Foundation

/// One participant's state. It stores an arrival estimate, never their location.
public struct Participant: Codable, Equatable, Sendable, Identifiable {

    public let userID: UUID
    /// User-provided display name, or `nil` if none is set.
    public let displayName: String?
    public let mode: TravelMode
    /// Anchored arrival estimate. It becomes fixed only after ``leftAt`` is set.
    public let etaTimestamp: Date?
    /// Initial arrival estimate used to grade later delays.
    public let baselineETA: Date?
    /// Most recently measured journey duration. This is not location data.
    public let travelTime: TimeInterval?
    /// Time the device detected departure from its private, on-device origin.
    public let leftAt: Date?
    public let status: ParticipantStatus
    public let updatedAt: Date
    /// The flight they are taking, when ``mode`` is ``TravelMode/flying``.
    public let flight: ParticipantFlight?

    public var id: UUID { userID }

    public init(
        userID: UUID,
        displayName: String? = nil,
        mode: TravelMode,
        etaTimestamp: Date? = nil,
        baselineETA: Date? = nil,
        travelTime: TimeInterval? = nil,
        leftAt: Date? = nil,
        status: ParticipantStatus = .invited,
        updatedAt: Date = Date(),
        flight: ParticipantFlight? = nil
    ) {
        self.userID = userID
        self.displayName = displayName
        self.mode = mode
        self.etaTimestamp = etaTimestamp
        self.baselineETA = baselineETA
        self.travelTime = travelTime
        self.leftAt = leftAt
        self.status = status
        self.updatedAt = updatedAt
        self.flight = flight
    }

    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case displayName = "display_name"
        case mode
        case etaTimestamp = "eta_timestamp"
        case baselineETA = "baseline_eta"
        case travelTime = "travel_seconds"
        case leftAt = "left_at"
        case status
        case updatedAt = "updated_at"
        // The flight is stored flat on the row; see migration 20261203130000.
        case flightNumber = "flight_number"
        case flightDate = "flight_date"
        case flightAccessMode = "flight_access_mode"
        case flightEgressMode = "flight_egress_mode"
        case flightCheckedBag = "flight_checked_bag"
        case flightEgressSeconds = "flight_egress_seconds"
        case flightStatus = "flight_status"
        case flightCheckedAt = "flight_checked_at"
        case flightFrom = "flight_from"
        case flightFromName = "flight_from_name"
        case flightTo = "flight_to"
        case flightToName = "flight_to_name"
        case flightDepartsAt = "flight_departs_at"
        case flightDepartsScheduledAt = "flight_departs_scheduled_at"
        case flightArrivesAt = "flight_arrives_at"
        case flightArrivesScheduledAt = "flight_arrives_scheduled_at"
        case flightTerminal = "flight_terminal"
        case flightGate = "flight_gate"
        case flightBaggageClaim = "flight_baggage_claim"
    }

    /// The flight columns, for a PostgREST selection.
    public static let flightColumns = [
        "flight_number", "flight_date", "flight_access_mode", "flight_egress_mode",
        "flight_checked_bag", "flight_egress_seconds", "flight_status", "flight_checked_at",
        "flight_from", "flight_from_name", "flight_to", "flight_to_name",
        "flight_departs_at", "flight_departs_scheduled_at", "flight_arrives_at",
        "flight_arrives_scheduled_at", "flight_terminal", "flight_gate", "flight_baggage_claim",
    ].joined(separator: ",")

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        userID = try container.decode(UUID.self, forKey: .userID)
        displayName = try container.decodeIfPresent(String.self, forKey: .displayName)
        mode = try container.decode(TravelMode.self, forKey: .mode)
        etaTimestamp = try container.decodeIfPresent(Date.self, forKey: .etaTimestamp)
        baselineETA = try container.decodeIfPresent(Date.self, forKey: .baselineETA)
        travelTime = try container.decodeIfPresent(TimeInterval.self, forKey: .travelTime)
        leftAt = try container.decodeIfPresent(Date.self, forKey: .leftAt)
        status = try container.decode(ParticipantStatus.self, forKey: .status)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        flight = try Self.decodeFlight(from: container)
    }

    private static func decodeFlight(
        from container: KeyedDecodingContainer<CodingKeys>
    ) throws -> ParticipantFlight? {
        // Rows from before flights, or not flying, have no number.
        guard
            let number = try? container.decodeIfPresent(FlightNumber.self, forKey: .flightNumber),
            let day = try? container.decodeIfPresent(FlightDay.self, forKey: .flightDate)
        else { return nil }

        let plan = FlightPlan(
            number: number,
            day: day,
            accessMode: try container.decodeIfPresent(String.self, forKey: .flightAccessMode)
                .flatMap(TravelMode.init(rawValue:)),
            egressMode: try container.decodeIfPresent(String.self, forKey: .flightEgressMode)
                .flatMap(TravelMode.init(rawValue:)),
            checkedBag: try container.decodeIfPresent(Bool.self, forKey: .flightCheckedBag) ?? false
        )

        var progress: FlightProgress?
        if let status = try container.decodeIfPresent(String.self, forKey: .flightStatus)
            .flatMap(FlightStatus.init(rawValue:)) {
            progress = FlightProgress(
                status: status,
                checkedAt: try container.decodeIfPresent(Date.self, forKey: .flightCheckedAt),
                from: try container.decodeIfPresent(String.self, forKey: .flightFrom),
                fromName: try container.decodeIfPresent(String.self, forKey: .flightFromName),
                to: try container.decodeIfPresent(String.self, forKey: .flightTo),
                toName: try container.decodeIfPresent(String.self, forKey: .flightToName),
                departsAt: try container.decodeIfPresent(Date.self, forKey: .flightDepartsAt),
                departsScheduledAt: try container.decodeIfPresent(Date.self, forKey: .flightDepartsScheduledAt),
                arrivesAt: try container.decodeIfPresent(Date.self, forKey: .flightArrivesAt),
                arrivesScheduledAt: try container.decodeIfPresent(Date.self, forKey: .flightArrivesScheduledAt),
                terminal: try container.decodeIfPresent(String.self, forKey: .flightTerminal),
                gate: try container.decodeIfPresent(String.self, forKey: .flightGate),
                baggageClaim: try container.decodeIfPresent(String.self, forKey: .flightBaggageClaim)
            )
        }
        return ParticipantFlight(
            plan: plan,
            progress: progress,
            egressTime: try container.decodeIfPresent(TimeInterval.self, forKey: .flightEgressSeconds)
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(userID, forKey: .userID)
        try container.encodeIfPresent(displayName, forKey: .displayName)
        try container.encode(mode, forKey: .mode)
        try container.encodeIfPresent(etaTimestamp, forKey: .etaTimestamp)
        try container.encodeIfPresent(baselineETA, forKey: .baselineETA)
        try container.encodeIfPresent(travelTime, forKey: .travelTime)
        try container.encodeIfPresent(leftAt, forKey: .leftAt)
        try container.encode(status, forKey: .status)
        try container.encode(updatedAt, forKey: .updatedAt)
        guard let flight else { return }
        try container.encode(flight.plan.number, forKey: .flightNumber)
        try container.encode(flight.plan.day, forKey: .flightDate)
        try container.encodeIfPresent(flight.plan.accessMode, forKey: .flightAccessMode)
        try container.encodeIfPresent(flight.plan.egressMode, forKey: .flightEgressMode)
        try container.encode(flight.plan.checkedBag, forKey: .flightCheckedBag)
        try container.encodeIfPresent(flight.egressTime, forKey: .flightEgressSeconds)
        guard let progress = flight.progress else { return }
        try container.encode(progress.status, forKey: .flightStatus)
        try container.encodeIfPresent(progress.checkedAt, forKey: .flightCheckedAt)
        try container.encodeIfPresent(progress.from, forKey: .flightFrom)
        try container.encodeIfPresent(progress.fromName, forKey: .flightFromName)
        try container.encodeIfPresent(progress.to, forKey: .flightTo)
        try container.encodeIfPresent(progress.toName, forKey: .flightToName)
        try container.encodeIfPresent(progress.departsAt, forKey: .flightDepartsAt)
        try container.encodeIfPresent(progress.departsScheduledAt, forKey: .flightDepartsScheduledAt)
        try container.encodeIfPresent(progress.arrivesAt, forKey: .flightArrivesAt)
        try container.encodeIfPresent(progress.arrivesScheduledAt, forKey: .flightArrivesScheduledAt)
        try container.encodeIfPresent(progress.terminal, forKey: .flightTerminal)
        try container.encodeIfPresent(progress.gate, forKey: .flightGate)
        try container.encodeIfPresent(progress.baggageClaim, forKey: .flightBaggageClaim)
    }

    /// Whether an attending participant has departed.
    public var hasLeft: Bool { status.isTravelling && leftAt != nil }

    /// Whether their arrival is a fixed time rather than "now + journey":
    /// once they have set off, or once their flight's arrival is known,
    /// which does not wait for them to leave home.
    public var hasFixedArrival: Bool {
        hasLeft || (status.isTravelling && mode == .flying && etaTimestamp != nil)
    }

    /// Whether this participant keeps a bide alive past its lifetime: they are
    /// still on the way to it. Matches `delete_finished_bides` on the server.
    public func keepsBideAlive(now: Date = Date()) -> Bool {
        guard status == .accepted else { return false }
        if now.timeIntervalSince(updatedAt) < BideState.activityWindow, leftAt != nil || mode == .flying {
            return true
        }
        guard mode == .flying, let flight, flight.status.isUnderway else { return false }
        // The server compares days in UTC; so does this.
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return flight.plan.day >= FlightDay(now.addingTimeInterval(-24 * 60 * 60), calendar: utc)
    }

    /// Current journey duration, including a fallback for rows created before
    /// `travel_seconds` was added.
    public var journey: TimeInterval? {
        if let travelTime { return max(0, travelTime) }
        guard let etaTimestamp else { return nil }
        return max(0, etaTimestamp.timeIntervalSince(updatedAt))
    }

    /// Expected arrival at `now`. Before departure, it remains relative to the clock.
    public func arrival(now: Date = Date()) -> Date? {
        guard status.isTravelling else { return nil }
        if hasFixedArrival { return etaTimestamp }
        return journey.map { now.addingTimeInterval($0) }
    }

    /// Remaining duration, counting down only after departure.
    public func remainingTravel(now: Date = Date()) -> TimeInterval? {
        guard status.isTravelling else { return nil }
        if hasFixedArrival, let etaTimestamp { return max(0, etaTimestamp.timeIntervalSince(now)) }
        return journey
    }

    /// Delay relative to the baseline ETA. Delay grading begins after departure.
    public var delayGrade: DelayGrade? {
        guard let etaTimestamp, let baselineETA else { return nil }
        guard hasFixedArrival || status == .arrived else { return .onSchedule }
        return DelayGrade(projected: etaTimestamp, planned: baselineETA)
    }
}

/// A bide and its participant state.
public struct BideState: Codable, Equatable, Sendable, Identifiable {

    public let bideID: UUID
    public let destinationName: String
    public let lat: Double
    public let lng: Double
    /// Target arrival time, or `nil` for an ASAP bide.
    public let scheduledFor: Date?
    public let arrivalStyle: ArrivalStyle
    /// Whether non-creators follow the creator instead of attending.
    public let isSolo: Bool
    public let createdAt: Date
    public let createdBy: UUID
    public let participants: [Participant]

    public var id: UUID { bideID }

    public init(
        bideID: UUID,
        destinationName: String,
        lat: Double,
        lng: Double,
        scheduledFor: Date? = nil,
        arrivalStyle: ArrivalStyle = .onTime,
        isSolo: Bool = false,
        createdAt: Date,
        createdBy: UUID,
        participants: [Participant]
    ) {
        self.bideID = bideID
        self.destinationName = destinationName
        self.lat = lat
        self.lng = lng
        self.scheduledFor = scheduledFor
        self.arrivalStyle = arrivalStyle
        self.isSolo = isSolo
        self.createdAt = createdAt
        self.createdBy = createdBy
        self.participants = participants
    }

    enum CodingKeys: String, CodingKey {
        case bideID = "id"
        case destinationName = "destination_name"
        case lat
        case lng
        case scheduledFor = "scheduled_for"
        case arrivalStyle = "arrival_style"
        case isSolo = "is_solo"
        case createdAt = "created_at"
        case createdBy = "created_by"
        case participants
    }

    /// Decodes missing embedded participants as an empty list.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bideID = try container.decode(UUID.self, forKey: .bideID)
        destinationName = try container.decode(String.self, forKey: .destinationName)
        lat = try container.decode(Double.self, forKey: .lat)
        lng = try container.decode(Double.self, forKey: .lng)
        scheduledFor = try container.decodeIfPresent(Date.self, forKey: .scheduledFor)
        arrivalStyle = try container.decodeIfPresent(ArrivalStyle.self, forKey: .arrivalStyle) ?? .onTime
        isSolo = try container.decodeIfPresent(Bool.self, forKey: .isSolo) ?? false
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        createdBy = try container.decode(UUID.self, forKey: .createdBy)
        participants = try container.decodeIfPresent([Participant].self, forKey: .participants) ?? []
    }
}

extension BideState {

    /// The invitation data used to build a shareable tile URL.
    public var invite: BideInvite {
        BideInvite(
            bideID: bideID,
            destinationName: destinationName,
            lat: lat,
            lng: lng,
            scheduledFor: scheduledFor,
            arrivalStyle: arrivalStyle,
            createdAt: createdAt
        )
    }

    /// Whether the shared plan is the one `invite` describes. Coordinates and
    /// times are compared with tolerance because both pass through the server.
    public func matches(_ invite: BideInvite) -> Bool {
        let sameTime: Bool
        switch (scheduledFor, invite.scheduledFor) {
        case (nil, nil): sameTime = true
        case let (lhs?, rhs?): sameTime = abs(lhs.timeIntervalSince(rhs)) < 1
        default: sameTime = false
        }
        return sameTime
            && destinationName == invite.destinationName
            && abs(lat - invite.lat) < 1e-6
            && abs(lng - invite.lng) < 1e-6
    }

    public func participant(_ userID: UUID) -> Participant? {
        participants.first { $0.userID == userID }
    }

    /// Returns every participant except the specified user.
    public func participants(besides userID: UUID) -> [Participant] {
        participants.filter { $0.userID != userID }
    }

    /// Participants currently travelling to the destination.
    public var travellers: [Participant] {
        participants.filter { $0.status.isTravelling }
    }

    /// Participants shown in attendee rosters, excluding declines and watchers.
    public var roster: [Participant] {
        participants.filter { $0.status != .declined && !$0.status.isWatching }
    }

    /// Participants following the journey without attending.
    public var watchers: [Participant] {
        participants.filter { $0.status.isWatching }
    }

    /// Whether the specified user follows the journey without attending.
    public func isWatching(_ userID: UUID?) -> Bool {
        guard let userID else { return false }
        return participant(userID)?.status.isWatching == true
    }

    /// Whether any invitation remains unanswered.
    public var isAwaitingAnswers: Bool {
        participants.contains { $0.status.isAwaitingAnswer }
    }

    /// Whether every roster participant has arrived. Watchers do not affect completion.
    public var isComplete: Bool {
        let answered = roster
        return !answered.isEmpty && answered.allSatisfy { $0.status == .arrived }
    }

    /// How long a bide lasts after its scheduled time, or its creation for an
    /// ASAP bide, unless someone is still on the way to it.
    public static let lifetime: TimeInterval = 6 * 60 * 60

    /// How long a traveller's last update keeps a bide past its lifetime.
    public static let activityWindow: TimeInterval = 24 * 60 * 60

    /// Whether the bide is over: past its lifetime with nobody still on the
    /// way. The server deletes it then (`delete_finished_bides`).
    public func isExpired(now: Date = Date()) -> Bool {
        guard now.timeIntervalSince(scheduledFor ?? createdAt) > Self.lifetime else { return false }
        return !participants.contains { $0.keepsBideAlive(now: now) }
    }

    /// Returns the traveller with the latest projected arrival.
    public func furthestTraveller(now: Date = Date()) -> Participant? {
        travellers
            .filter { $0.arrival(now: now) != nil }
            .max { ($0.arrival(now: now) ?? now) < ($1.arrival(now: now) ?? now) }
    }

    /// Returns the scheduled arrival or latest traveller arrival for an ASAP bide.
    public func targetArrival(now: Date = Date()) -> Date? {
        scheduledFor ?? furthestTraveller(now: now)?.arrival(now: now)
    }

    /// Returns the user's occupied travel window, if an arrival can be calculated.
    public func travelWindow(for userID: UUID, now: Date = Date()) -> TravelWindow? {
        guard let arrival = targetArrival(now: now) else { return nil }
        guard let travelTime = participant(userID)?.remainingTravel(now: now) else {
            // Without a personal ETA, reserve the shared arrival instant.
            return TravelWindow(leaveAt: arrival, arriveAt: arrival)
        }
        return TravelWindow(arriveAt: arrival, travelTime: travelTime)
    }

    public var conflictCandidate: ScheduleConflict.Candidate? {
        guard let window = travelWindow(for: createdBy) else { return nil }
        return ScheduleConflict.Candidate(id: bideID, destination: destination, window: window)
    }
}
