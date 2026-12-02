import CoreLocation
import CryptoKit
import EventKit
import Foundation
import BideKit

/// Converts opted-in calendar events with locations into solo bides.
@MainActor
final class CalendarScanner {

    /// Future calendar window scanned for candidate events.
    private static let horizon: TimeInterval = 24 * 60 * 60
    private static let convertedKey = "bide.calendar.converted"
    private static let enabledKey = "bide.calendar.autoCreate"

    /// Whether the user turned on solo bides for calendar events.
    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    /// Shared by every scanner, so Settings and Home never convert at once.
    private static var isSyncing = false

    private let store = EKEventStore()
    private let geocoder = CLGeocoder()
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var isAuthorized: Bool {
        EKEventStore.authorizationStatus(for: .event) == .fullAccess
    }

    /// Requests full event access because EventKit offers no read-only query grant.
    func requestAccess() async -> Bool {
        (try? await store.requestFullAccessToEvents()) ?? false
    }

    /// Creates solo bides for upcoming events that have not been converted.
    ///
    /// Runs whenever the app comes to the foreground, so events added later
    /// are picked up. An event that overlaps an existing bide is skipped for
    /// good; one that fails for another reason is retried next time.
    func sync(into bides: BideStore) async {
        guard Self.isEnabled, isAuthorized, let userID = bides.userID, !Self.isSyncing else { return }
        Self.isSyncing = true
        defer { Self.isSyncing = false }

        // Conflict checks need the user's current bides.
        await bides.refresh()

        for (occurrence, draft) in await upcomingDrafts() {
            guard let invite = draft.invite(id: Self.bideID(for: occurrence, userID: userID)) else { continue }
            switch await bides.createQuietly(invite, mode: draft.mode) {
            case .created, .clashes:
                markConverted(occurrence)
            case .failed:
                // Likely offline; the rest would fail the same way.
                return
            }
        }
    }

    /// Returns unconverted upcoming events whose locations can be resolved,
    /// keyed by occurrence.
    func upcomingDrafts(now: Date = Date(), limit: Int = 5) async -> [(occurrence: String, draft: BidePlanDraft)] {
        guard isAuthorized else { return [] }

        let predicate = store.predicateForEvents(
            withStart: now,
            end: now.addingTimeInterval(Self.horizon),
            calendars: nil
        )

        let converted = converted
        var drafts: [(String, BidePlanDraft)] = []
        for event in store.events(matching: predicate).sorted(by: { $0.startDate < $1.startDate }) {
            guard drafts.count < limit else { break }
            // All-day events have no time to arrive by. The predicate also
            // matches events already under way, which are too late to leave for.
            guard !event.isAllDay, event.startDate > now, let occurrence = Self.occurrence(of: event) else {
                continue
            }
            guard !converted.contains(occurrence), !Self.wasConvertedBeforeOccurrenceKeys(event, converted) else {
                continue
            }
            guard let destination = await destination(for: event) else { continue }

            drafts.append((
                occurrence,
                BidePlanDraft(destination: destination, mode: .driving, scheduledFor: event.startDate)
            ))
        }
        return drafts
    }

    /// Marks an occurrence as converted so later scans skip it.
    func markConverted(_ occurrence: String) {
        defaults.set(Array(converted.union([occurrence])), forKey: Self.convertedKey)
    }

    private var converted: Set<String> {
        Set(defaults.stringArray(forKey: Self.convertedKey) ?? [])
    }

    /// Identifies one occurrence. Every occurrence of a repeating event
    /// shares its event identifier, so the start time is part of the key.
    private static func occurrence(of event: EKEvent) -> String? {
        guard let identifier = event.eventIdentifier else { return nil }
        return "\(identifier)@\(Int(event.startDate.timeIntervalSince1970))"
    }

    /// Converted records used to hold bare event identifiers. Honour them for
    /// one-off events; for repeating ones they would block every occurrence.
    private static func wasConvertedBeforeOccurrenceKeys(_ event: EKEvent, _ converted: Set<String>) -> Bool {
        guard !event.hasRecurrenceRules, let identifier = event.eventIdentifier else { return false }
        return converted.contains(identifier)
    }

    /// A bide ID fixed by the occurrence and user, so creating it twice
    /// finds the first one instead of making a duplicate.
    private static func bideID(for occurrence: String, userID: UUID) -> UUID {
        let digest = SHA256.hash(data: Data("bide.calendar|\(userID.uuidString)|\(occurrence)".utf8))
        var bytes = Array(digest.prefix(16))
        // Mark it as a version 4, RFC 4122 variant UUID.
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    /// Uses EventKit coordinates when present, otherwise geocodes the location text.
    private func destination(for event: EKEvent) async -> Destination? {
        let name = event.structuredLocation?.title ?? event.location
        guard let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        if let coordinate = event.structuredLocation?.geoLocation?.coordinate {
            return Destination(name: name, coordinate: coordinate)
        }

        guard let placemark = try? await geocoder.geocodeAddressString(name).first,
              let coordinate = placemark.location?.coordinate
        else { return nil }

        return Destination(name: name, coordinate: coordinate)
    }
}
