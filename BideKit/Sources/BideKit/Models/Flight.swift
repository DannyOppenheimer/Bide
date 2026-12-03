import Foundation

// MARK: - Flight number

/// An airline flight number as AeroAPI and the database take it: the airline's
/// two-character IATA or three-letter ICAO code, then the number, upper case,
/// with no spaces ("UA123", "B6915", "BAW286").
///
/// Privacy: a flight number and its date say where somebody will be. Never log
/// one (see docs/diagnostics.md).
public struct FlightNumber: Hashable, Codable, Sendable {

    public let rawValue: String

    /// Accepts what people type: any case, with spaces or a hyphen ("ua 123").
    public init?(_ text: String) {
        let compact = text.uppercased().filter { !$0.isWhitespace && $0 != "-" }
        guard
            compact.range(of: #"^[A-Z0-9]{2}[A-Z]?[0-9]{1,4}[A-Z]?$"#, options: .regularExpression) != nil,
            Self.airline(in: compact).contains(where: \.isLetter)
        else { return nil }
        rawValue = compact
    }

    /// The airline code and the number with a space between: "UA 123".
    public var displayName: String {
        let airline = Self.airline(in: rawValue)
        return "\(airline) \(rawValue.dropFirst(airline.count))"
    }

    /// The airline code: three characters when the third is a letter (ICAO),
    /// otherwise two (IATA, which may include a digit, as in "B6").
    private static func airline(in compact: String) -> Substring {
        let characters = Array(compact)
        let isICAO = characters.count > 3 && characters[2].isLetter
        return compact.prefix(isICAO ? 3 : 2)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let number = FlightNumber(raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "not a flight number")
        }
        self = number
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// MARK: - Departure day

/// The day a flight departs, in the departure airport's calendar, as the
/// traveller sees it on their ticket. Stored as `yyyy-MM-dd`.
public struct FlightDay: Hashable, Comparable, Codable, Sendable {

    public let year: Int
    public let month: Int
    public let day: Int

    public init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    /// The day `date` falls on in `calendar`.
    public init(_ date: Date, calendar: Calendar = .current) {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        self.init(year: parts.year ?? 1970, month: parts.month ?? 1, day: parts.day ?? 1)
    }

    public init?(string: String) {
        let parts = string.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, (1...12).contains(parts[1]), (1...31).contains(parts[2]) else { return nil }
        self.init(year: parts[0], month: parts[1], day: parts[2])
    }

    public var string: String {
        String(format: "%04d-%02d-%02d", year, month, day)
    }

    /// Midday on this day in `calendar`, safely inside it whatever the time zone.
    public func date(calendar: Calendar = .current) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12)) ?? Date()
    }

    public static func < (lhs: FlightDay, rhs: FlightDay) -> Bool {
        (lhs.year, lhs.month, lhs.day) < (rhs.year, rhs.month, rhs.day)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let day = FlightDay(string: try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "not a yyyy-MM-dd date")
        }
        self = day
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(string)
    }
}

// MARK: - What the traveller enters

/// The flight a participant is taking, and how they get to and from it.
public struct FlightPlan: Codable, Equatable, Sendable {

    public var number: FlightNumber
    public var day: FlightDay
    /// How they get to the departure airport; `nil` if they are already there.
    public var accessMode: TravelMode?
    /// How they get from the arrival airport; `nil` if the destination is there.
    public var egressMode: TravelMode?
    /// Whether they wait at baggage claim.
    public var checkedBag: Bool

    public init(
        number: FlightNumber,
        day: FlightDay,
        accessMode: TravelMode? = nil,
        egressMode: TravelMode? = nil,
        checkedBag: Bool = false
    ) {
        self.number = number
        self.day = day
        self.accessMode = accessMode
        self.egressMode = egressMode
        self.checkedBag = checkedBag
    }
}

/// The flight fields of a plan form, before they are known to be valid.
public struct FlightDraft: Equatable, Sendable {

    /// As typed, such as "ua 123".
    public var number: String
    /// Departure day; `nil` means the day of the meetup, or today.
    public var departureDate: Date?
    public var accessMode: TravelMode?
    public var egressMode: TravelMode?
    public var checkedBag: Bool

    public init(
        number: String = "",
        departureDate: Date? = nil,
        accessMode: TravelMode? = .driving,
        egressMode: TravelMode? = .driving,
        checkedBag: Bool = false
    ) {
        self.number = number
        self.departureDate = departureDate
        self.accessMode = accessMode
        self.egressMode = egressMode
        self.checkedBag = checkedBag
    }

    public init(_ plan: FlightPlan, calendar: Calendar = .current) {
        self.init(
            number: plan.number.displayName,
            departureDate: plan.day.date(calendar: calendar),
            accessMode: plan.accessMode,
            egressMode: plan.egressMode,
            checkedBag: plan.checkedBag
        )
    }

    /// The day the flight departs, given the meetup's time.
    public func departureDay(meetingAt scheduledFor: Date?, now: Date = Date(), calendar: Calendar = .current) -> Date {
        departureDate ?? scheduledFor ?? now
    }

    /// The plan, or `nil` while the flight number is not one.
    public func plan(meetingAt scheduledFor: Date?, now: Date = Date(), calendar: Calendar = .current) -> FlightPlan? {
        guard let number = FlightNumber(number) else { return nil }
        return FlightPlan(
            number: number,
            day: FlightDay(departureDay(meetingAt: scheduledFor, now: now, calendar: calendar), calendar: calendar),
            accessMode: accessMode.flatMap { $0.isGround ? $0 : nil },
            egressMode: egressMode.flatMap { $0.isGround ? $0 : nil },
            checkedBag: checkedBag
        )
    }
}

// MARK: - What FlightAware says

/// A flight's progress as backend/flights last saw it, matching
/// `participants.flight_status`.
public enum FlightStatus: String, Codable, Sendable, CaseIterable {
    /// Not looked up yet. Flights more than a day ahead wait for FlightAware's window.
    case pending
    /// FlightAware has no flight with this number on this day.
    case notFound = "not_found"
    case scheduled
    /// Pushed back from the gate.
    case departed
    case airborne
    /// On the runway, not yet at the gate.
    case landed
    /// At the gate.
    case arrived
    case cancelled
    case diverted

    /// Whether the flight still has a journey ahead of it, as the server's
    /// cleanup (`delete_finished_bides`) counts it.
    public var isUnderway: Bool {
        switch self {
        case .pending, .scheduled, .departed, .airborne, .landed: true
        case .notFound, .arrived, .cancelled, .diverted: false
        }
    }
}

/// A flight's schedule and progress, written by backend/flights.
public struct FlightProgress: Equatable, Sendable {

    public let status: FlightStatus
    public let checkedAt: Date?
    /// Departure airport code, IATA where there is one ("JFK").
    public let from: String?
    public let fromName: String?
    /// Arrival airport code ("SFO").
    public let to: String?
    public let toName: String?
    /// Gate departure: actual, else estimated, else scheduled.
    public let departsAt: Date?
    public let departsScheduledAt: Date?
    /// Gate arrival: actual, else estimated, else scheduled.
    public let arrivesAt: Date?
    public let arrivesScheduledAt: Date?
    public let terminal: String?
    public let gate: String?
    public let baggageClaim: String?

    public init(
        status: FlightStatus,
        checkedAt: Date? = nil,
        from: String? = nil,
        fromName: String? = nil,
        to: String? = nil,
        toName: String? = nil,
        departsAt: Date? = nil,
        departsScheduledAt: Date? = nil,
        arrivesAt: Date? = nil,
        arrivesScheduledAt: Date? = nil,
        terminal: String? = nil,
        gate: String? = nil,
        baggageClaim: String? = nil
    ) {
        self.status = status
        self.checkedAt = checkedAt
        self.from = from
        self.fromName = fromName
        self.to = to
        self.toName = toName
        self.departsAt = departsAt
        self.departsScheduledAt = departsScheduledAt
        self.arrivesAt = arrivesAt
        self.arrivesScheduledAt = arrivesScheduledAt
        self.terminal = terminal
        self.gate = gate
        self.baggageClaim = baggageClaim
    }

    /// How far the gate arrival is behind schedule; negative when early.
    public var lateness: TimeInterval? {
        guard let arrivesAt, let arrivesScheduledAt else { return nil }
        return arrivesAt.timeIntervalSince(arrivesScheduledAt)
    }
}

/// A flying participant's flight: what they entered, and what FlightAware says.
public struct ParticipantFlight: Equatable, Sendable {

    public let plan: FlightPlan
    /// `nil` until backend/flights has seen the row.
    public let progress: FlightProgress?
    /// Gate to destination, as their phone last worked it out.
    public let egressTime: TimeInterval?

    public init(plan: FlightPlan, progress: FlightProgress? = nil, egressTime: TimeInterval? = nil) {
        self.plan = plan
        self.progress = progress
        self.egressTime = egressTime
    }

    public var status: FlightStatus { progress?.status ?? .pending }
}
