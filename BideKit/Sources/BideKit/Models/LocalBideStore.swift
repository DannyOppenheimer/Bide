import Foundation

/// What this device decided about a bide.
public struct LocalAnswer: Codable, Equatable, Sendable {

    public let status: ParticipantStatus
    public let mode: TravelMode
    /// Departure time calculated when the participant accepted.
    public let leaveAt: Date?
    public let answeredAt: Date
    /// The version of the invitation this answer was given to. A sender may
    /// change an invitation before it is answered, which keeps its ID but
    /// replaces the tile; `nil` for answers recorded before this was stored.
    public let invite: BideInvite?

    public init(
        status: ParticipantStatus,
        mode: TravelMode,
        leaveAt: Date? = nil,
        answeredAt: Date = Date(),
        invite: BideInvite? = nil
    ) {
        self.status = status
        self.mode = mode
        self.leaveAt = leaveAt
        self.answeredAt = answeredAt
        self.invite = invite
    }

    /// Whether this answer was given to `invite`, rather than to an earlier
    /// version the sender has since changed. Answers without a recorded
    /// invitation predate changes and apply to every version.
    public func applies(to invite: BideInvite) -> Bool {
        self.invite.map { $0 == invite } ?? true
    }
}

/// Caches this process's answers for immediate tile rendering.
/// The server remains the authoritative source for participant state.
public struct LocalBideStore: @unchecked Sendable {

    /// `UserDefaults` is thread-safe, which supports the unchecked conformance.
    private let defaults: UserDefaults
    private let keyPrefix = "bide.answer."

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func answer(for bideID: UUID) -> LocalAnswer? {
        guard let data = defaults.data(forKey: key(bideID)) else { return nil }
        return try? JSONDecoder().decode(LocalAnswer.self, from: data)
    }

    /// The answer this device gave to this exact version of an invitation.
    public func answer(to invite: BideInvite) -> LocalAnswer? {
        answer(for: invite.bideID).flatMap { $0.applies(to: invite) ? $0 : nil }
    }

    public func record(_ answer: LocalAnswer, for bideID: UUID) {
        guard let data = try? JSONEncoder().encode(answer) else { return }
        defaults.set(data, forKey: key(bideID))
    }

    public func clear(_ bideID: UUID) {
        defaults.removeObject(forKey: key(bideID))
    }

    private func key(_ bideID: UUID) -> String { keyPrefix + bideID.uuidString }
}
