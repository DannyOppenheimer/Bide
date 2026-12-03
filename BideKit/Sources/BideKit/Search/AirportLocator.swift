import Foundation
import MapKit
import Observation

/// An airport as Apple Maps knows it.
public struct Airport: Equatable, Sendable {
    /// The code it was looked up by ("SFO").
    public let code: String
    /// Where it is, as a place to route to or from. Never a person's location.
    public let place: Destination
    /// ISO country code, to tell an international flight from a domestic one.
    public let countryCode: String?

    public init(code: String, place: Destination, countryCode: String?) {
        self.code = code
        self.place = place
        self.countryCode = countryCode
    }
}

/// Finds airports with MapKit, on the device. FlightAware names a flight's
/// airports by code; routing to and from them needs coordinates, which the
/// server never holds.
@MainActor
public final class AirportLocator {

    public static let shared = AirportLocator()

    /// Within this distance of an airport's map point counts as at it.
    /// Terminals of large airports are a few kilometres from it.
    public static let airportRadius: CLLocationDistance = 3_000

    private var cache: [String: Airport] = [:]

    public init() {}

    /// The airport with this code if it has already been found.
    public func cached(code: String) -> Airport? { cache[code] }

    /// The airport with this code, looked up once per launch.
    /// - Parameter name: FlightAware's name for it, tried when the code finds nothing.
    public func airport(code: String, name: String? = nil) async -> Airport? {
        if let cached = cache[code] { return cached }
        for query in ["\(code) airport", name].compactMap({ $0 }) {
            if let found = await search(query, code: code) {
                cache[code] = found
                return found
            }
        }
        return nil
    }

    /// Whether a place is at an airport: a destination at arrivals, or the
    /// user's position as they enter a flight. Answered on the device.
    public func isAtAirport(_ coordinate: CLLocationCoordinate2D) async -> Bool {
        let request = MKLocalPointsOfInterestRequest(center: coordinate, radius: Self.airportRadius)
        request.pointOfInterestFilter = MKPointOfInterestFilter(including: [.airport])
        do {
            let response = try await MKLocalSearch(request: request).start()
            return !response.mapItems.isEmpty
        } catch {
            return false
        }
    }

    private func search(_ query: String, code: String) async -> Airport? {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.resultTypes = .pointOfInterest
        request.pointOfInterestFilter = MKPointOfInterestFilter(including: [.airport])
        guard
            let response = try? await MKLocalSearch(request: request).start(),
            let item = response.mapItems.first
        else { return nil }
        return Airport(
            code: code,
            place: Destination(name: item.name ?? code, coordinate: item.placemark.coordinate),
            countryCode: item.placemark.countryCode
        )
    }
}

/// What the flight part of a plan form needs to know about where things are:
/// whether the user is at an airport now (no need to ask how they get to one)
/// and whether the destination is at one (no need to ask how they leave it).
@MainActor
@Observable
public final class FlightFormContext {

    /// `nil` until checked.
    public private(set) var isAtAirport: Bool?
    public private(set) var destinationIsAtAirport: Bool?

    @ObservationIgnored private let locations: (any LocationProviding)?
    @ObservationIgnored private let airports: AirportLocator
    @ObservationIgnored private var checkedDestination: Destination?

    /// - Parameters:
    ///   - locations: `nil` skips the "already at the airport" check.
    ///   - airports: Optional because default arguments are evaluated outside
    ///     actor isolation; `nil` uses the shared locator.
    public init(locations: (any LocationProviding)?, airports: AirportLocator? = nil) {
        self.locations = locations
        self.airports = airports ?? .shared
    }

    /// Checks where the user is, once.
    public func checkPosition() async {
        guard isAtAirport == nil, let locations else { return }
        guard let here = try? await locations.currentLocation() else { return }
        isAtAirport = await airports.isAtAirport(here.coordinate)
    }

    /// Checks a destination, again only when it changes.
    public func check(destination: Destination?) async {
        guard destination != checkedDestination else { return }
        checkedDestination = destination
        destinationIsAtAirport = nil
        guard let destination else { return }
        let atAirport = await airports.isAtAirport(destination.coordinate)
        // A newer destination may have been chosen while this one was checked.
        guard destination == checkedDestination else { return }
        destinationIsAtAirport = atAirport
    }
}
