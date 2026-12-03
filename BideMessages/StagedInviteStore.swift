import Foundation
import BideKit

/// A tile placed in the Messages input field and not yet sent.
///
/// Staging is not sending: the sender may still remove the tile, so nothing
/// about it is recorded (the conversation is not occupied, no bide exists on
/// the server, the app has nothing to claim) until Messages reports it sent.
/// Two signals confirm a send, because either can be missed:
///
/// - `didStartSending`, when the drawer is still open as the sender taps the
///   send arrow.
/// - The sent bubble itself, drawn on the sender's phone by a transcript
///   instance, which works however long after staging the arrow was tapped.
struct StagedInvite: Codable, Equatable {

    enum Kind: String, Codable {
        /// A new invitation.
        case new
        /// A replacement for an invitation nobody has answered yet.
        case change
    }

    let kind: Kind
    let invite: BideInvite
    let mode: TravelMode
    let conversationKey: String
    let stagedAt: Date
    /// The sender's flight, when they are flying. Absent from tiles staged
    /// before flights existed.
    var flight: FlightPlan?
}

/// Staged tiles, one per conversation: a second Send replaces the first in
/// the input field, so only the latest can be sent.
///
/// Kept in the extension's own defaults. Only the extension stages tiles,
/// and the app must not act on one that may never be sent.
struct StagedInviteStore {

    private let defaults: UserDefaults
    private static let key = "bide.stagedInvites"
    /// A tile left unsent this long is abandoned.
    private static let lifetime: TimeInterval = 24 * 60 * 60

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func invite(inConversation key: String) -> StagedInvite? {
        entries()[key]
    }

    func invite(_ bideID: UUID) -> StagedInvite? {
        entries().values.first { $0.invite.bideID == bideID }
    }

    func save(_ staged: StagedInvite) {
        var all = entries()
        all[staged.conversationKey] = staged
        write(all)
    }

    /// Removes and returns the staged tile for this bide, so each send is
    /// confirmed once however many signals report it.
    func take(_ bideID: UUID) -> StagedInvite? {
        var all = entries()
        guard let match = all.first(where: { $0.value.invite.bideID == bideID }) else { return nil }
        all[match.key] = nil
        write(all)
        return match.value
    }

    private func entries(now: Date = Date()) -> [String: StagedInvite] {
        guard
            let data = defaults.data(forKey: Self.key),
            let decoded = try? JSONDecoder().decode([String: StagedInvite].self, from: data)
        else { return [:] }
        return decoded.filter { now.timeIntervalSince($0.value.stagedAt) < Self.lifetime }
    }

    private func write(_ entries: [String: StagedInvite]) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: Self.key)
    }
}
