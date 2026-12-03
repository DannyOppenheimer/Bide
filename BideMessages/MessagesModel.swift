import Foundation
import Observation
import BideKit

/// Presentation state and actions for the extension's SwiftUI screens.
/// Closure-based actions keep the views independent from the Messages framework.
@MainActor
@Observable
final class MessagesModel {

    enum Screen: Equatable {
        /// No selected message; show the compose form.
        case compose
        /// No selected message and no durable account for sending.
        case signInRequired
        /// An unanswered invitation from another participant.
        case respond(BideTileMessage)
        /// Another participant's journey offered for tracking.
        case track(BideTileMessage)
        /// The local user's tile or an invitation already answered on this device.
        case status(BideTileMessage, ParticipantRole)
        /// This conversation already holds an active Bide from this device.
        case occupied(SentInvite)
        /// The sender is changing an invitation nobody has answered yet.
        case change(PendingInvite)
        /// Another participant's answer to an invitation sent from this device.
        case othersAnswer(BideTileMessage)
    }

    var screen: Screen = .compose
    var draft = BidePlanDraft()
    /// The replacement plan while changing an unanswered invitation, kept
    /// apart from ``draft`` so a half-written new Bide survives.
    var changeDraft = BidePlanDraft()
    /// Recipient travel mode, independent from the compose draft's mode.
    var replyMode: TravelMode = .walking
    /// The recipient's flight, when ``replyMode`` is flying.
    var replyFlight = FlightDraft()
    /// Whether the user, or a destination, is at an airport, for flights.
    let flightContext = FlightFormContext(locations: LocationService(background: false))
    /// Opaque key for the open conversation, set by the view controller.
    @ObservationIgnored var conversationKey: String?
    /// A tile waiting in this conversation's input field, not yet sent.
    var staged: StagedInvite?

    /// Optional one-shot travel preview for the response screen.
    private(set) var preview: ETAReading?
    private(set) var previewFailed = false
    private(set) var isWorking = false

    let search = PlaceSearchService()

    @ObservationIgnored private let eta: any ETAEngine
    @ObservationIgnored private let store: LocalBideStore
    @ObservationIgnored private let profile: BideProfileStore
    @ObservationIgnored private let sent: SentInviteStore
    @ObservationIgnored private let pending: PendingInviteStore
    @ObservationIgnored private var previewTask: Task<Void, Never>?

    /// Stages a tile in the conversation; the user still sends it manually.
    @ObservationIgnored var onCompose: ((BidePlanDraft) -> Void)?
    /// Replaces an unanswered invitation's tile with the changed plan.
    @ObservationIgnored var onChange: ((BidePlanDraft, PendingInvite) -> Void)?
    /// Hands acceptance to the container app for identity and continuous ETA work.
    @ObservationIgnored var onAccept: ((BideTileMessage, TravelMode, Date?, FlightPlan?) -> Void)?
    @ObservationIgnored var onDecline: ((BideTileMessage) -> Void)?
    /// Hands a tracking request to the container app without starting a local ETA.
    @ObservationIgnored var onTrack: ((BideTileMessage) -> Void)?
    /// Requests the expanded Messages presentation.
    @ObservationIgnored var onNeedsRoom: (() -> Void)?
    /// Opens the container app for account creation.
    @ObservationIgnored var onNeedsAccount: (() -> Void)?
    /// Opens the container app to manage existing sessions.
    @ObservationIgnored var onNeedsApp: (() -> Void)?
    /// Takes the sender out of a bide they ended here.
    @ObservationIgnored var onEnd: ((UUID) -> Void)?

    init(
        eta: any ETAEngine,
        store: LocalBideStore = LocalBideStore(),
        profile: BideProfileStore = BideProfileStore(),
        sent: SentInviteStore = SentInviteStore(),
        pending: PendingInviteStore = PendingInviteStore()
    ) {
        self.eta = eta
        self.store = store
        self.profile = profile
        self.sent = sent
        self.pending = pending
    }

    // MARK: - Screen

    /// Selects the screen for the current tile and participant role.
    func present(tile: BideTileMessage?, role: ParticipantRole) {
        // Messages re-renders on every presentation change, including the
        // expansion the change form asks for; keep the form open through it.
        if case .change(let changing) = screen, tile == nil || tile?.invite.bideID == changing.id {
            return
        }

        previewTask?.cancel()
        preview = nil
        previewFailed = false

        // An ended tile describes nothing that can still happen, and answering
        // it would create a bide that has already expired.
        guard let tile, !tile.invite.hasEnded() else {
            // Re-read shared auth state because the extension may survive an app round trip.
            guard profile.isSignedInWithApple else {
                screen = .signInRequired
                return
            }
            screen = composeScreen()
            return
        }

        // Show local status instead of presenting the same invitation again.
        // An answer to an earlier version does not count: the sender changed
        // the plan, so it is asked again.
        if let answered = store.answer(to: tile.invite) {
            screen = .status(
                BideTileMessage(
                    invite: tile.invite,
                    answer: answered.status,
                    leaveAt: answered.leaveAt,
                    senderName: tile.senderName,
                    isTrackingInvite: tile.isTrackingInvite
                ),
                role
            )
            return
        }

        switch role {
        case .recipient:
            // Someone's reply to an invitation sent from here. In a group the
            // reply is also where everyone else answers from, so only the
            // invitation's sender is shown the reply instead of the form.
            if let answer = tile.answer, answer != .invited, sentFromHere(tile.invite.bideID) {
                screen = .othersAnswer(tile)
                return
            }
            // Tracking does not need the recipient's mode or travel-time preview.
            if tile.isTrackingInvite {
                screen = .track(tile)
                return
            }
            screen = .respond(tile)
            replyMode = .walking
            startPreview(for: tile.invite.destination)
        case .sender, .indeterminate:
            screen = .status(tile, role)
        }
    }

    /// Starts a best-effort one-shot ETA preview for the response screen.
    func startPreview(for destination: Destination) {
        previewTask?.cancel()
        // Drop the previous mode's estimate: it would otherwise stay on screen
        // and set the departure recorded by an Accept made before this one lands.
        preview = nil
        previewFailed = false
        // A flight's timing comes from the flight once it has been looked up.
        guard replyMode.isGround else {
            previewFailed = true
            return
        }
        previewTask = Task { [weak self] in
            guard let self else { return }
            do {
                let reading = try await eta.estimate(to: destination, mode: replyMode)
                guard !Task.isCancelled else { return }
                preview = reading
                previewFailed = false
            } catch {
                guard !Task.isCancelled else { return }
                preview = nil
                previewFailed = true
            }
        }
    }

    // MARK: - Actions

    func compose() {
        guard draft.isComplete else { return }
        // Enforce durable identity even if compose is invoked outside its normal screen.
        guard profile.isSignedInWithApple else {
            onNeedsAccount?()
            return
        }
        // One Bide per conversation, checked here as well because this is the
        // call that writes.
        if let occupying = sent.live(inConversation: conversationKey) {
            screen = .occupied(occupying)
            return
        }
        onCompose?(draft)
    }

    /// Ends the active Bide in this conversation and returns to the compose form.
    ///
    /// The container app performs the deletion; the conversation is released
    /// here so the replacement can be written without leaving Messages.
    func endOccupyingBide(_ occupying: SentInvite) {
        sent.revoke(occupying.bideID)
        store.clear(occupying.bideID)
        onEnd?(occupying.bideID)
        screen = composeScreen()
    }

    /// The invitation, if it was sent from this device and nobody has answered
    /// it yet, so it can still be changed by replacing its tile.
    ///
    /// The container app removes the pending record once it joins the bide
    /// someone accepted; from then on the bide is edited in the app.
    func unanswered(_ bideID: UUID) -> PendingInvite? {
        pending.invite(bideID)
    }

    /// The unanswered invitation behind the local user's own tile, if any.
    func changeable(_ tile: BideTileMessage, role: ParticipantRole) -> PendingInvite? {
        guard role != .recipient, tile.answer == nil, !tile.isTrackingInvite else { return nil }
        return unanswered(tile.invite.bideID)
    }

    /// Opens the change form, filled with the invitation as it was sent.
    func beginChange(_ invite: PendingInvite) {
        search.clear()
        changeDraft = BidePlanDraft(
            destination: invite.invite.destination,
            mode: invite.mode,
            scheduledFor: invite.invite.scheduledFor,
            arrivalStyle: invite.invite.arrivalStyle
        )
        screen = .change(invite)
        onNeedsRoom?()
    }

    func sendChange(_ invite: PendingInvite) {
        guard changeDraft.isComplete else { return }
        guard profile.isSignedInWithApple else {
            onNeedsAccount?()
            return
        }
        // Answered and claimed since the form opened: the bide now exists on
        // the server and is edited in the app.
        guard let current = unanswered(invite.id) else {
            screen = composeScreen()
            return
        }
        onChange?(changeDraft, current)
        screen = composeScreen()
    }

    func cancelChange() {
        search.clear()
        screen = composeScreen()
    }

    /// Whether this device sent the invitation with this ID.
    private func sentFromHere(_ bideID: UUID) -> Bool {
        sent.all().contains { $0.bideID == bideID } || pending.invite(bideID) != nil
    }

    /// Compose, unless this conversation already holds an active Bide.
    private func composeScreen() -> Screen {
        guard let occupying = sent.live(inConversation: conversationKey) else { return .compose }
        return .occupied(occupying)
    }

    /// The recipient's flight, or `nil` when not flying or not yet valid.
    func replyFlightPlan(for tile: BideTileMessage) -> FlightPlan? {
        guard replyMode == .flying else { return nil }
        return replyFlight.plan(meetingAt: tile.invite.scheduledFor)
    }

    /// Whether Accept has what it needs: a flight number, when flying.
    func canAccept(_ tile: BideTileMessage) -> Bool {
        replyMode != .flying || replyFlightPlan(for: tile) != nil
    }

    func accept(_ tile: BideTileMessage) {
        guard canAccept(tile) else { return }
        isWorking = true
        defer { isWorking = false }

        // Store the current departure estimate for a self-updating transcript countdown.
        let leaveAt = departure(for: tile)
        store.record(
            LocalAnswer(status: .accepted, mode: replyMode, leaveAt: leaveAt, invite: tile.invite),
            for: tile.invite.bideID
        )
        onAccept?(tile, replyMode, leaveAt, replyFlightPlan(for: tile))
        screen = .status(BideTileMessage(invite: tile.invite, answer: .accepted, leaveAt: leaveAt), .sender)
    }

    /// Starts following another participant without recording a local journey.
    func track(_ tile: BideTileMessage) {
        isWorking = true
        defer { isWorking = false }

        onTrack?(tile)
        screen = .status(
            BideTileMessage(
                invite: tile.invite,
                answer: .watching,
                senderName: tile.senderName,
                isTrackingInvite: true
            ),
            .sender
        )
    }

    func decline(_ tile: BideTileMessage) {
        store.record(
            LocalAnswer(status: .declined, mode: replyMode, invite: tile.invite),
            for: tile.invite.bideID
        )
        onDecline?(tile)
        screen = .status(BideTileMessage(invite: tile.invite, answer: .declined), .sender)
    }

    /// Calculates a local departure for fixed-time invitations.
    /// Arrive-together plans require roster state available only in the container app.
    private func departure(for tile: BideTileMessage) -> Date? {
        guard tile.invite.arrivalStyle != .together else { return nil }
        guard let travelTime = preview?.travelTime else { return nil }
        guard let scheduled = tile.invite.scheduledFor else { return Date() }
        return scheduled.addingTimeInterval(-travelTime)
    }
}

extension MessagesModel.Screen {

    /// Name for diagnostics, without the tile or plan it carries.
    var logName: String {
        switch self {
        case .compose: "compose"
        case .signInRequired: "signInRequired"
        case .respond: "respond"
        case .track: "track"
        case .status: "status"
        case .occupied: "occupied"
        case .change: "change"
        case .othersAnswer: "othersAnswer"
        }
    }
}
