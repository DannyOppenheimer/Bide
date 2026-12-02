import Messages
import SwiftUI
import UIKit
import BideKit
import BideUI

/// Hosts SwiftUI screens and integrates them with Messages conversations and layouts.
/// The extension stages and renders tiles but delegates identity, server writes,
/// background work, and continuous ETA tracking to the container app.
final class MessagesViewController: MSMessagesAppViewController {

    private let profile = BideProfileStore()
    private let answers = LocalBideStore(defaults: .bideShared)
    /// Which conversations already hold a Bide, shared with the container app.
    private let sent = SentInviteStore()
    /// Pending invitations shared with the container app through the App Group.
    private let pending = PendingInviteStore()
    /// The Messages session each sent invitation lives in.
    private let sessions = MessageSessionStore()

    /// The message this instance is about when Messages created it for a
    /// transcript tap and did not select that message. Reset on dismissal.
    private var focused: FocusedMessage?

    private lazy var model: MessagesModel = {
        // The extension may request only a foreground, one-shot location estimate.
        let model = MessagesModel(
            eta: MapKitETAEngine(locations: LocationService(background: false)),
            store: answers
        )
        model.onCompose = { [weak self] draft in self?.stage(draft) }
        model.onChange = { [weak self] draft, original in self?.change(original, to: draft) }
        model.onAccept = { [weak self] tile, mode, leaveAt in self?.accept(tile, mode: mode, leaveAt: leaveAt) }
        model.onDecline = { [weak self] tile in self?.decline(tile) }
        model.onTrack = { [weak self] tile in self?.track(tile) }
        model.onNeedsRoom = { [weak self] in self?.requestPresentationStyle(.expanded) }
        model.onNeedsAccount = { [weak self] in self?.openApp() }
        model.onNeedsApp = { [weak self] in self?.openApp() }
        return model
    }()

    private var host: UIHostingController<AnyView>?

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(BideColor.background)
    }

    override func willBecomeActive(with conversation: MSConversation) {
        super.willBecomeActive(with: conversation)
        render(for: conversation)
    }

    override func didResignActive(with conversation: MSConversation) {
        super.didResignActive(with: conversation)
        // The next activation may be the app drawer, with no tile involved,
        // or another conversation, where a half-finished change has no place.
        focused = nil
        if case .change = model.screen { model.cancelChange() }
    }

    override func didSelect(_ message: MSMessage, conversation: MSConversation) {
        render(for: conversation)
        // Expand the drawer to fit the response forms.
        switch model.screen {
        case .respond, .track:
            requestPresentationStyle(.expanded)
        default:
            break
        }
    }

    override func didReceive(_ message: MSMessage, conversation: MSConversation) {
        render(for: conversation)
    }

    override func didTransition(to presentationStyle: MSMessagesAppPresentationStyle) {
        super.didTransition(to: presentationStyle)
        guard let conversation = activeConversation else { return }
        render(for: conversation)
    }

    /// Returns a deterministic transcript bubble size without external work.
    override func contentSizeThatFits(_ size: CGSize) -> CGSize {
        guard presentationStyle == .transcript, let host else { return size }
        let fitted = host.sizeThatFits(in: CGSize(width: size.width, height: .greatestFiniteMagnitude))
        return CGSize(width: size.width, height: min(fitted.height, size.height))
    }

    // MARK: - Rendering

    private func render(for conversation: MSConversation) {
        let message = focus(in: conversation)
        let tile = message?.url.flatMap(BideTileMessage.init(url:))
        let role = ParticipantRole(
            senderIdentifier: message?.senderIdentifier ?? ParticipantRole.unassignedIdentifier,
            localIdentifier: conversation.localParticipantIdentifier
        )

        if presentationStyle == .transcript {
            // Transcript rendering performs no network or location work.
            guard let tile else { return }
            present(
                AnyView(
                    TranscriptView(
                        tile: tile,
                        senderName: tile.senderName,
                        role: role,
                        localAnswer: answers.answer(to: tile.invite),
                        isSentFromHere: sentFromHere(tile.invite.bideID),
                        open: { [weak self] in self?.expand(from: message) }
                    )
                )
            )
            return
        }

        model.conversationKey = conversation.bideConversationKey
        model.present(tile: tile, role: role)
        present(
            AnyView(
                ExtensionRootView(model: model, isExpanded: presentationStyle == .expanded)
            )
        )
    }

    /// The message this instance presents: the selected one, or the tapped
    /// transcript message handed over by ``expand(from:)``.
    private func focus(in conversation: MSConversation) -> FocusedMessage? {
        if let selected = conversation.selectedMessage {
            // Messages selected the tapped bubble itself; the handoff is spent.
            if presentationStyle != .transcript { TapHandoff.clear() }
            return FocusedMessage(selected)
        }
        guard presentationStyle != .transcript else { return nil }
        if focused == nil { focused = TapHandoff.take() }
        return focused
    }

    /// Opens a transcript tile in the expanded extension.
    ///
    /// A live layout's bubble receives its own taps, so Messages does not open
    /// the extension by itself. Asked from a transcript instance, Messages
    /// creates a separate expanded instance; the message is handed over in
    /// case that instance starts without it selected.
    private func expand(from message: FocusedMessage?) {
        if let message { TapHandoff.store(message) }
        requestPresentationStyle(.expanded)
    }

    /// Whether the invitation with this ID was sent from this device.
    private func sentFromHere(_ bideID: UUID) -> Bool {
        pending.invite(bideID) != nil || sent.all().contains { $0.bideID == bideID }
    }

    /// The session to reply in, so an answer replaces the bubble it answers.
    private func replySession(in conversation: MSConversation) -> MSSession {
        conversation.selectedMessage?.session ?? focused?.session ?? MSSession()
    }

    /// Reuses the hosting controller while replacing its SwiftUI root view.
    private func present(_ view: AnyView) {
        if let host {
            host.rootView = view
            return
        }

        let host = UIHostingController(rootView: view)
        host.view.backgroundColor = .clear
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        self.view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: self.view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: self.view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: self.view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: self.view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        self.host = host
    }

    // MARK: - Actions

    /// Stages a new tile in Messages and records it for later app reconciliation.
    /// The user sends it manually; conflict checks wait until someone accepts.
    private func stage(_ draft: BidePlanDraft) {
        guard
            let conversation = activeConversation,
            let invite = draft.invite()
        else { return }

        // Enforce a durable identity at the point where a tile is staged.
        guard profile.isSignedInWithApple else {
            openApp()
            return
        }

        let tile = BideTileMessage(invite: invite, senderName: profile.displayName)
        let session = MSSession()

        // Sending an invitation does not yet commit the sender to a journey.
        insert(tile, summary: "Meet at \(invite.destinationName)?", into: conversation, session: session) { [weak self] in
            self?.requestPresentationStyle(.compact)
        }
        // Kept so a change before anyone answers replaces this bubble.
        sessions.remember(session, for: invite.bideID)

        // The container app claims this invitation after a recipient accepts.
        pending.add(PendingInvite(invite: invite, mode: draft.mode))

        // Occupy the conversation, so a second tile cannot be sent to the same
        // people until this one is ended or expires.
        sent.record(
            SentInvite(
                bideID: invite.bideID,
                conversationKey: conversation.bideConversationKey,
                destinationName: invite.destinationName,
                scheduledFor: invite.scheduledFor
            )
        )
    }

    /// Replaces an unanswered invitation with a changed plan.
    ///
    /// Until someone accepts, the tile is the only copy of the plan, so the
    /// change is a new tile with the same bide ID in the original bubble's
    /// session, which Messages shows in place of the original. If someone
    /// accepted the old version in the meantime, the container app brings the
    /// bide up to date when it claims it (see `PendingInvite.revisedAt`).
    private func change(_ original: PendingInvite, to draft: BidePlanDraft) {
        guard
            let conversation = activeConversation,
            let invite = draft.invite(id: original.id)
        else { return }

        guard profile.isSignedInWithApple else {
            openApp()
            return
        }

        let tile = BideTileMessage(invite: invite, senderName: profile.displayName)
        let session = originalSession(for: original.id, in: conversation)

        insert(
            tile,
            summary: "Changed: meet at \(invite.destinationName)?",
            into: conversation,
            session: session
        ) { [weak self] in
            self?.requestPresentationStyle(.compact)
        }
        sessions.remember(session, for: invite.bideID)

        pending.add(PendingInvite(invite: invite, mode: draft.mode, revisedAt: Date()))
        sent.record(
            SentInvite(
                bideID: invite.bideID,
                conversationKey: conversation.bideConversationKey,
                destinationName: invite.destinationName,
                scheduledFor: invite.scheduledFor
            )
        )
    }

    /// The session holding the invitation's bubble: the open message's when
    /// the change started from that bubble, else the one recorded on sending.
    private func originalSession(for bideID: UUID, in conversation: MSConversation) -> MSSession {
        let current = conversation.selectedMessage.map { FocusedMessage($0) } ?? focused
        if let current,
           current.url.flatMap(BideTileMessage.init(url:))?.invite.bideID == bideID,
           let session = current.session {
            return session
        }
        // Without it the change still works, but as a second bubble.
        return sessions.session(for: bideID) ?? MSSession()
    }

    private func accept(_ tile: BideTileMessage, mode: TravelMode, leaveAt: Date?) {
        guard let conversation = activeConversation else { return }

        let answered = BideTileMessage(
            invite: tile.invite,
            answer: .accepted,
            leaveAt: leaveAt,
            senderName: profile.displayName
        )
        insert(
            answered,
            summary: "On the way to \(tile.invite.destinationName)",
            into: conversation,
            session: replySession(in: conversation)
        )
        open(answered.appURL(), action: .accept, mode: mode)
    }

    /// Starts following a journey without inserting a watcher response into the thread.
    private func track(_ tile: BideTileMessage) {
        let watching = BideTileMessage(
            invite: tile.invite,
            answer: .watching,
            senderName: tile.senderName,
            isTrackingInvite: true
        )
        answers.record(LocalAnswer(status: .watching, mode: .walking, invite: tile.invite), for: tile.invite.bideID)
        open(watching.appURL(), action: .track, mode: .walking)
    }

    /// Opens the container app for sign-in without attaching an invitation.
    private func openApp() {
        guard let url = URL(string: "\(BideInvite.appScheme)://") else { return }
        extensionContext?.open(url)
    }

    private func decline(_ tile: BideTileMessage) {
        guard let conversation = activeConversation else { return }

        let answered = BideTileMessage(
            invite: tile.invite,
            answer: .declined,
            senderName: profile.displayName
        )
        // Declining requires no container-app work.
        insert(
            answered,
            summary: "Can't make it to \(tile.invite.destinationName)",
            into: conversation,
            session: replySession(in: conversation)
        ) { [weak self] in
            self?.requestPresentationStyle(.compact)
        }
    }

    // MARK: - Messages plumbing

    /// Stages a message in `session`; a message in an existing session replaces
    /// that session's bubble in the transcript.
    private func insert(
        _ tile: BideTileMessage,
        summary: String,
        into conversation: MSConversation,
        session: MSSession,
        then completion: (() -> Void)? = nil
    ) {
        let message = MSMessage(session: session)
        message.url = tile.webURL()
        message.summaryText = summary
        message.layout = layout(for: tile)

        conversation.insert(message) { error in
            if let error {
                assertionFailure("Failed to insert tile: \(error)")
            }
            DispatchQueue.main.async { completion?() }
        }
    }

    /// Creates a live layout with a snapshot fallback for unsupported devices.
    private func layout(for tile: BideTileMessage) -> MSMessageLayout {
        let template = MSMessageTemplateLayout()
        template.image = tileSnapshot(for: tile)
        template.caption = tile.invite.destinationName
        template.subcaption = tile.isTrackingInvite
            ? BideFormat.soloSchedule(tile.invite.scheduledFor)
            : BideFormat.schedule(tile.invite.scheduledFor)
        return MSMessageLiveLayout(alternateLayout: template)
    }

    /// Renders the tile snapshot used by the fallback layout.
    private func tileSnapshot(for tile: BideTileMessage) -> UIImage? {
        // Drawn for other people's devices, so any answer is the sender's.
        let view = BideTileView.transcript(
            invite: tile.invite,
            senderName: tile.senderName,
            role: .recipient,
            answer: tile.answer,
            leaveAt: tile.leaveAt,
            isTrackingInvite: tile.isTrackingInvite,
            answerIsMine: false,
            canAnswer: false
        )
        .frame(width: 300)
        .padding(8)
        .background(BideColor.background)

        let renderer = ImageRenderer(content: view)
        renderer.scale = UIScreen.main.scale
        return renderer.uiImage
    }

    /// Action the container app should perform after handoff.
    private enum HandOff: String {
        case accept
        /// Joins as a watcher without starting a local ETA.
        case track
    }

    private func open(_ url: URL, action: HandOff, mode: TravelMode) {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        var items = components.percentEncodedQueryItems ?? []
        items.append(URLQueryItem(name: "action", value: action.rawValue))
        items.append(URLQueryItem(name: "mode", value: mode.rawValue))
        components.percentEncodedQueryItems = items

        guard let handOff = components.url else { return }
        extensionContext?.open(handOff) { [weak self] opened in
            guard opened else { return }
            DispatchQueue.main.async { self?.requestPresentationStyle(.compact) }
        }
    }
}

/// The parts of a message the extension presents, from a selection or a tap.
private struct FocusedMessage {
    let url: URL?
    let senderIdentifier: UUID
    let session: MSSession?

    init(url: URL?, senderIdentifier: UUID, session: MSSession?) {
        self.url = url
        self.senderIdentifier = senderIdentifier
        self.session = session
    }

    init(_ message: MSMessage) {
        self.init(
            url: message.url,
            senderIdentifier: message.senderParticipantIdentifier,
            session: message.session
        )
    }
}

/// Carries a tapped transcript message to the expanded instance Messages
/// creates for it. Short-lived, and kept in the extension's own defaults:
/// the two instances need not share memory.
private enum TapHandoff {

    private struct Payload: Codable {
        let url: URL
        let sender: UUID
        let session: Data?
        let tappedAt: Date
    }

    private static let key = "bide.tapHandoff"
    /// Long enough for Messages to bring up the expanded instance.
    private static let freshness: TimeInterval = 30

    static func store(_ message: FocusedMessage) {
        guard let url = message.url else { return }
        let payload = Payload(
            url: url,
            sender: message.senderIdentifier,
            session: message.session.flatMap(MessageSessionStore.archive),
            tappedAt: Date()
        )
        guard let data = try? JSONEncoder().encode(payload) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    /// Returns and removes a recent handoff.
    static func take(now: Date = Date()) -> FocusedMessage? {
        defer { clear() }
        guard
            let data = UserDefaults.standard.data(forKey: key),
            let payload = try? JSONDecoder().decode(Payload.self, from: data),
            now.timeIntervalSince(payload.tappedAt) < freshness
        else { return nil }
        return FocusedMessage(
            url: payload.url,
            senderIdentifier: payload.sender,
            session: payload.session.flatMap(MessageSessionStore.unarchive)
        )
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: key)
    }
}

/// Remembers the Messages session each invitation was sent in, so changing
/// the invitation replaces its bubble rather than adding a second one.
/// Sessions mean nothing outside Messages, so they stay in the extension's
/// own defaults rather than the App Group.
struct MessageSessionStore {

    private struct Entry: Codable {
        let session: Data
        let savedAt: Date
    }

    private let defaults: UserDefaults
    private static let key = "bide.messageSessions"
    /// Comfortably longer than an unanswered invitation can stay changeable.
    private static let lifetime: TimeInterval = 3 * 24 * 60 * 60

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func session(for bideID: UUID) -> MSSession? {
        entries()[bideID.uuidString].flatMap { Self.unarchive($0.session) }
    }

    func remember(_ session: MSSession, for bideID: UUID, now: Date = Date()) {
        guard let data = Self.archive(session) else { return }
        var kept = entries().filter { now.timeIntervalSince($0.value.savedAt) < Self.lifetime }
        kept[bideID.uuidString] = Entry(session: data, savedAt: now)
        guard let encoded = try? JSONEncoder().encode(kept) else { return }
        defaults.set(encoded, forKey: Self.key)
    }

    private func entries() -> [String: Entry] {
        guard let data = defaults.data(forKey: Self.key) else { return [:] }
        return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
    }

    static func archive(_ session: MSSession) -> Data? {
        try? NSKeyedArchiver.archivedData(withRootObject: session, requiringSecureCoding: true)
    }

    static func unarchive(_ data: Data) -> MSSession? {
        try? NSKeyedUnarchiver.unarchivedObject(ofClass: MSSession.self, from: data)
    }
}

extension MSConversation {

    /// Stable, opaque thread key built from sorted, app-scoped participant IDs.
    /// Returns an empty key until Messages identifies the recipients.
    var bideConversationKey: String {
        remoteParticipantIdentifiers
            .map(\.uuidString)
            .sorted()
            .joined(separator: "+")
    }
}
