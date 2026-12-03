import Foundation

/// Flights entered on this device, by bide, shared through the App Group.
///
/// The Messages extension sets a flight on the server when it creates or
/// joins a bide, but only in the foreground and only if the network allows.
/// Whatever it cannot do, the container app does on its next refresh from
/// what is kept here: it sends the stored flight to every bide whose row
/// does not already have it.
public struct FlightPlanStore: @unchecked Sendable {

    /// `UserDefaults` is thread-safe, which supports the unchecked conformance.
    private let defaults: UserDefaults
    private static let key = "bide.flightPlans"
    /// A plan nobody has used in this long belongs to a trip that is over.
    private static let lifetime: TimeInterval = 14 * 24 * 60 * 60

    private struct Entry: Codable {
        let plan: FlightPlan
        let savedAt: Date
    }

    public init(defaults: UserDefaults = .bideShared) {
        self.defaults = defaults
    }

    public func plan(for bideID: UUID) -> FlightPlan? {
        entries()[bideID.uuidString]?.plan
    }

    public func save(_ plan: FlightPlan, for bideID: UUID, now: Date = Date()) {
        var all = entries(now: now)
        all[bideID.uuidString] = Entry(plan: plan, savedAt: now)
        write(all)
    }

    public func forget(_ bideID: UUID) {
        var all = entries()
        guard all.removeValue(forKey: bideID.uuidString) != nil else { return }
        write(all)
    }

    private func entries(now: Date = Date()) -> [String: Entry] {
        guard
            let data = defaults.data(forKey: Self.key),
            let decoded = try? JSONDecoder().decode([String: Entry].self, from: data)
        else { return [:] }
        return decoded.filter { now.timeIntervalSince($0.value.savedAt) < Self.lifetime }
    }

    private func write(_ entries: [String: Entry]) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: Self.key)
    }
}
