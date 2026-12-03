import Foundation

/// Fixed allowances around a flight, in seconds.
public enum FlightTimings {

    /// Getting off the plane and out to the kerb or the arrivals hall.
    public static let deplaning: TimeInterval = 15 * 60
    /// Waiting at baggage claim.
    public static let baggage: TimeInterval = 20 * 60
    /// Immigration and customs after an international flight.
    public static let customs: TimeInterval = 30 * 60

    /// How long before the scheduled departure to be at the airport.
    public static let domesticLead: TimeInterval = 2 * 60 * 60
    public static let internationalLead: TimeInterval = 3 * 60 * 60

    /// Gate to the airport's exit: getting off, bags, customs. When the
    /// destination is at the airport, this is the whole of the egress.
    public static func exit(checkedBag: Bool, international: Bool) -> TimeInterval {
        deplaning + (checkedBag ? baggage : 0) + (international ? customs : 0)
    }

    /// Gate to destination: the exit plus the trip from the airport.
    public static func egress(checkedBag: Bool, international: Bool, trip: TimeInterval?) -> TimeInterval {
        exit(checkedBag: checkedBag, international: international) + max(0, trip ?? 0)
    }

    /// When to leave for the departure airport.
    public static func leaveForAirport(
        departingAt departure: Date,
        international: Bool,
        travelTime: TimeInterval
    ) -> Date {
        departure.addingTimeInterval(-(international ? internationalLead : domesticLead) - max(0, travelTime))
    }

    /// Arrival at the destination after the gate: nobody leaves the airport
    /// before the exit allowance has run from the gate arrival, and the trip
    /// takes as long as the phone measures from where they are now.
    public static func arrival(
        gateArrival: Date,
        exit: TimeInterval,
        tripFromHere travelTime: TimeInterval,
        now: Date = Date()
    ) -> Date {
        max(now, gateArrival.addingTimeInterval(exit)).addingTimeInterval(max(0, travelTime))
    }
}

/// Where in a flight's day the traveller is, and so what their phone tracks.
public enum FlightLeg: Equatable, Sendable {

    /// Before the flight leaves: tracking the trip to the departure airport,
    /// when they are not already there.
    case toAirport(TravelMode)
    /// In the air, or with nothing to track: the flight sets the arrival.
    case inFlight
    /// Landed: tracking the trip from the arrival airport to the destination.
    /// On foot when the destination is at the airport.
    case fromAirport(TravelMode)
    /// Cancelled, diverted, unknown or still being looked up.
    case none

    public init(_ flight: ParticipantFlight) {
        switch flight.status {
        case .pending, .notFound, .scheduled:
            // The departure airport is only known once the flight is found.
            if flight.status == .scheduled, flight.progress?.from != nil, let access = flight.plan.accessMode {
                self = .toAirport(access)
            } else {
                self = .none
            }
        case .departed, .airborne:
            self = .inFlight
        case .landed, .arrived:
            self = .fromAirport(flight.plan.egressMode ?? .walking)
        case .cancelled, .diverted:
            self = .none
        }
    }

    /// The mode the ETA engine routes on this leg, if any.
    public var groundMode: TravelMode? {
        switch self {
        case .toAirport(let mode), .fromAirport(let mode): mode
        case .inFlight, .none: nil
        }
    }
}

extension BideFormat {

    /// The traveller's own headline while they are flying to a bide.
    public static func flightHeadline(
        _ flight: ParticipantFlight,
        plan: BidePlan,
        eta: Date?,
        now: Date = Date()
    ) -> String {
        let number = flight.plan.number.displayName
        let progress = flight.progress
        switch flight.status {
        case .pending:
            return "Looking up \(number)"
        case .notFound:
            let when = day(flight.plan.day.date(), now: now)
            let relative = when == "Today" || when == "Tomorrow"
            return relative ? "Couldn't find \(number) \(when.lowercased())" : "Couldn't find \(number) on \(when)"
        case .scheduled:
            if let leave = plan.departure, let from = progress?.from {
                return leavePhrase(at: leave, now: now, toward: from)
            }
            if let departs = progress?.departsAt {
                return "\(number) leaves at \(time(departs))"
            }
            return number
        case .departed, .airborne:
            guard let lands = progress?.arrivesAt else { return "In the air" }
            return "In the air · lands \(time(lands))"
        case .landed, .arrived:
            if plan.hasArrived { return "You're here" }
            guard let eta else { return "Landed" }
            return "Landed · there by \(time(eta))"
        case .cancelled:
            return "\(number) was cancelled"
        case .diverted:
            return "\(number) was diverted"
        }
    }

    /// A flying participant's flight, as everyone else sees it: "UA 123 · 25
    /// min late", "UA 123 · bags at 4".
    public static func flightNote(_ flight: ParticipantFlight) -> String {
        let number = flight.plan.number.displayName
        let progress = flight.progress
        let late = progress?.lateness.map { Int(($0 / 60).rounded()) } ?? 0
        let timing = late >= 15 ? "\(late) min late" : "on time"
        switch flight.status {
        case .pending: return number
        case .notFound: return "\(number) not found"
        case .scheduled: return "\(number) · \(timing)"
        case .departed, .airborne: return "\(number) · in the air"
        case .landed: return "\(number) · landed"
        case .arrived:
            if flight.plan.checkedBag, let claim = progress?.baggageClaim {
                return "\(number) · bags at \(claim)"
            }
            if let terminal = progress?.terminal { return "\(number) · terminal \(terminal)" }
            return "\(number) · landed"
        case .cancelled: return "\(number) cancelled"
        case .diverted: return "\(number) diverted"
        }
    }
}
