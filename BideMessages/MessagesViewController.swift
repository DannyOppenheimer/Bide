import Messages
import SwiftUI
import UIKit
import BideKit
import BideUI

/// Hosts SwiftUI screens and integrates them with Messages conversations and layouts.
///
/// The extension stages, sends and renders tiles, and makes the server writes
/// a tap asks for (creating, answering, changing and leaving a bide) with the
/// app's shared session; see ``ExtensionServer``. Identity, background work
/// and continuous ETA tracking stay in the container app.
final class MessagesViewController: MSMessagesAppViewController {

    private let profile = BideProfileStore()
    private let answers = LocalBideStore(defaults: .bideShared)
    /// Which conversations already hold a Bide, shared with the container app.
    private let sent = SentInviteStore()
    /// Pending invitations shared with the container app through the App Group.
    private let pending = PendingInviteStore()
    /// The Messages session each sent invitation lives in.
    private let sessions = MessageSessionStore()
    /// Tiles in the input field, recorded as sent only once Messages sends them.
    private let staged = StagedInviteStore()
    /// Flights entered here, for the app to send if this extension cannot.
    private let flightPlans = FlightPlanStore()
    /// Sessions of tiles staged by this instance, so a second Send replaces
    /// the tile in the input field rather than adding another.
    private var stagedSessions: [UUID: MSSession] = [:]
    private let server = ExtensionServer()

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
        model.onAccept = { [weak self] tile, mode, leaveAt, flight in
            self?.accept(tile, mode: mode, leaveAt: leaveAt, flight: flight)
        }
        model.onDecline = { [weak self] tile in self?.decline(tile) }
        model.onTrack = { [weak self] tile in self?.track(tile) }
        model.onNeedsRoom = { [weak self] in self?.requestPresentationStyle(.expanded) }
        model.onNeedsAccount = { [weak self] in self?.openApp() }
        model.onNeedsApp = { [weak self] in self?.openApp() }
        model.onEnd = { [weak self] bideID in self?.ended(bideID) }
        return model
    }()

    private var host: UIHostingController<AnyView>?
    /// The last view size logged, so layout passes log only real changes.
    private var loggedSize: CGSize?

    // MARK: - Lifecycle

    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        // Before anything else, so a failure in setup is on record.
        BideLog.configure(.messages)
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
        BideLog.info("lifecycle", "Controller created")
    }

    required init?(coder: NSCoder) {
        BideLog.configure(.messages)
        super.init(coder: coder)
        BideLog.info("lifecycle", "Controller created", ["from": "coder"])
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(BideColor.background)
        BideLog.info("lifecycle", "viewDidLoad", ["style": presentationStyle.logName])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        BideLog.info("lifecycle", "viewDidAppear", [
            "style": presentationStyle.logName,
            "size": view.bounds.size.logDescription,
            "host_attached": String(host?.view.superview != nil),
        ])
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = view.bounds.size
        guard size != loggedSize else { return }
        loggedSize = size
        // Transcript bubbles lay out often and in numbers; only the drawer is worth storing.
        if presentationStyle == .transcript {
            BideLog.debug("layout", "View resized", ["size": size.logDescription])
        } else {
            BideLog.info("layout", "View resized", [
                "size": size.logDescription,
                "host_size": host?.view.frame.size.logDescription ?? "none",
            ])
        }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        BideLog.notice("lifecycle", "Memory warning", ["style": presentationStyle.logName])
        BideLog.flushSoon(after: 0)
    }

    override func willBecomeActive(with conversation: MSConversation) {
        BideLog.info("lifecycle", "willBecomeActive", [
            "style": presentationStyle.logName,
            "has_selection": String(conversation.selectedMessage != nil),
        ])
        super.willBecomeActive(with: conversation)
        render(for: conversation)
    }

    override func didBecomeActive(with conversation: MSConversation) {
        super.didBecomeActive(with: conversation)
        BideLog.info("lifecycle", "didBecomeActive", ["style": presentationStyle.logName])
        BideLog.flushSoon(after: 3)
    }

    override func willResignActive(with conversation: MSConversation) {
        BideLog.info("lifecycle", "willResignActive", ["style": presentationStyle.logName])
        super.willResignActive(with: conversation)
    }

    override func didResignActive(with conversation: MSConversation) {
        BideLog.info("lifecycle", "didResignActive", ["style": presentationStyle.logName])
        BideLog.flushSoon(after: 0)
        super.didResignActive(with: conversation)
        // The next activation may be the app drawer, with no tile involved,
        // or another conversation, where a half-finished change has no place.
        focused = nil
        if case .change = model.screen { model.cancelChange() }
    }

    override func didSelect(_ message: MSMessage, conversation: MSConversation) {
        BideLog.info("messages", "didSelect", ["style": presentationStyle.logName])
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
        BideLog.info("messages", "didReceive", ["style": presentationStyle.logName])
        render(for: conversation)
    }

    /// The sender tapped the send arrow on a staged tile.
    override func didStartSending(_ message: MSMessage, conversation: MSConversation) {
        super.didStartSending(message, conversation: conversation)
        BideLog.info("messages", "didStartSending")
        guard let tile = message.url.flatMap(BideTileMessage.init(url:)) else { return }
        confirmSent(tile.invite.bideID, session: message.session)
    }

    /// The sender removed a staged tile from the input field: nothing was sent,
    /// so nothing is recorded.
    override func didCancelSending(_ message: MSMessage, conversation: MSConversation) {
        super.didCancelSending(message, conversation: conversation)
        BideLog.info("messages", "didCancelSending")
        guard let tile = message.url.flatMap(BideTileMessage.init(url:)) else { return }
        if staged.take(tile.invite.bideID) != nil {
            BideLog.info("action", "Staged tile removed unsent", ["bide": tile.invite.bideID.uuidString])
        }
        stagedSessions[tile.invite.bideID] = nil
        if presentationStyle != .transcript { render(for: conversation) }
    }

    override func willTransition(to presentationStyle: MSMessagesAppPresentationStyle) {
        BideLog.info("lifecycle", "willTransition", [
            "from": self.presentationStyle.logName,
            "to": presentationStyle.logName,
        ])
        super.willTransition(to: presentationStyle)
    }

    override func didTransition(to presentationStyle: MSMessagesAppPresentationStyle) {
        super.didTransition(to: presentationStyle)
        BideLog.info("lifecycle", "didTransition", ["to": presentationStyle.logName])
        guard let conversation = activeConversation else {
            BideLog.notice("lifecycle", "didTransition without an active conversation")
            return
        }
        render(for: conversation)
    }

    /// Returns a deterministic transcript bubble size without external work.
    override func contentSizeThatFits(_ size: CGSize) -> CGSize {
        guard presentationStyle == .transcript, let host else { return size }
        let fitted = host.sizeThatFits(in: CGSize(width: size.width, height: .greatestFiniteMagnitude))
        let result = CGSize(width: size.width, height: min(fitted.height, size.height))
        BideLog.debug("layout", "contentSizeThatFits", [
            "offered": size.logDescription,
            "fitted": result.logDescription,
        ])
        return result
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
            guard let tile else {
                BideLog.notice("render", "Transcript instance without a tile", [
                    "has_message": String(message != nil),
                ])
                return
            }
            BideLog.debug("render", "Transcript tile", ["role": role.rawValue])
            // The sender's own sent bubble confirms a send the drawer was not
            // open for. A staged tile is drawn too, but is still pending.
            if role == .sender,
               let shown = conversation.selectedMessage, !shown.isPending,
               staged.invite(tile.invite.bideID) != nil {
                confirmSent(tile.invite.bideID, session: shown.session)
            }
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
        model.staged = staged.invite(inConversation: conversation.bideConversationKey)
        model.present(tile: tile, role: role)
        BideLog.info("render", "Drawer screen chosen", [
            "style": presentationStyle.logName,
            "screen": model.screen.logName,
            "has_selection": String(conversation.selectedMessage != nil),
            "has_handoff": String(conversation.selectedMessage == nil && message != nil),
            "has_tile": String(tile != nil),
            "tile_answer": tile?.answer?.rawValue ?? "none",
            "role": role.rawValue,
        ])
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
        BideLog.info("transcript", "Tile tapped; requesting expanded", ["has_message": String(message != nil)])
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

        BideLog.info("render", "Hosting controller created", [
            "style": presentationStyle.logName,
            "size": self.view.bounds.size.logDescription,
        ])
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

    /// Places a new tile in the input field. Nothing is recorded until the
    /// sender sends it (see ``confirmSent(_:session:)``), since they may
    /// remove it instead.
    private func stage(_ draft: BidePlanDraft) {
        guard let conversation = activeConversation else {
            BideLog.error("action", "Cannot stage invitation", ["has_conversation": "false"])
            return
        }

        // Enforce a durable identity at the point where a tile is staged.
        guard profile.isSignedInWithApple else {
            openApp()
            return
        }

        // A second Send before the first is sent replaces it: same bide, same
        // session, so Messages swaps the tile in the input field.
        let key = conversation.bideConversationKey
        let previous = staged.invite(inConversation: key).flatMap { $0.kind == .new ? $0 : nil }
        guard let invite = draft.invite(id: previous?.invite.bideID ?? UUID()) else {
            BideLog.error("action", "Cannot stage invitation", ["draft_complete": String(draft.isComplete)])
            return
        }
        let session = stagedSessions[invite.bideID] ?? MSSession()
        stagedSessions[invite.bideID] = session

        BideLog.info("action", "Staging invitation", [
            "bide": invite.bideID.uuidString,
            "replacing": String(previous != nil),
        ])
        let tile = BideTileMessage(invite: invite, senderName: profile.displayName)
        insert(tile, summary: "Meet at \(invite.destinationName)?", into: conversation, session: session) { [weak self] in
            self?.requestPresentationStyle(.compact)
        }
        staged.save(StagedInvite(
            kind: .new,
            invite: invite,
            mode: draft.mode,
            conversationKey: key,
            stagedAt: Date(),
            flight: draft.flightPlan
        ))
        model.staged = staged.invite(inConversation: key)
    }

    /// Stages a changed plan for an invitation nobody has answered yet.
    ///
    /// The change is a new tile with the same bide ID in the original bubble's
    /// session, which Messages shows in place of the original once sent. If
    /// someone accepted the old version in the meantime, the bide is brought
    /// up to date when the change is sent (see `PendingInvite.revisedAt`).
    private func change(_ original: PendingInvite, to draft: BidePlanDraft) {
        guard
            let conversation = activeConversation,
            let invite = draft.invite(id: original.id)
        else { return }

        guard profile.isSignedInWithApple else {
            openApp()
            return
        }

        BideLog.info("action", "Staging a change", ["bide": invite.bideID.uuidString])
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
        staged.save(StagedInvite(
            kind: .change,
            invite: invite,
            mode: draft.mode,
            conversationKey: conversation.bideConversationKey,
            stagedAt: Date(),
            flight: draft.flightPlan
        ))
    }

    /// Records a tile Messages has sent: the conversation now holds the bide,
    /// the app can claim it, and the bide is created, or changed, on the
    /// server. Each send is confirmed once, by whichever signal comes first.
    private func confirmSent(_ bideID: UUID, session: MSSession?) {
        guard let entry = staged.take(bideID) else { return }
        let invite = entry.invite
        BideLog.info("action", entry.kind == .new ? "Invitation sent" : "Change sent", [
            "bide": bideID.uuidString,
            "style": presentationStyle.logName,
        ])

        // Kept so a change before anyone answers replaces this bubble.
        if let session { sessions.remember(session, for: bideID) }
        stagedSessions[bideID] = nil

        // The app claims this if the server write below does not land, and
        // sends the flight with it.
        if let flight = entry.flight { flightPlans.save(flight, for: bideID) }
        pending.add(PendingInvite(
            invite: invite,
            mode: entry.mode,
            revisedAt: entry.kind == .change ? Date() : nil
        ))
        // One Bide per conversation until this one is ended or expires.
        sent.record(
            SentInvite(
                bideID: bideID,
                conversationKey: entry.conversationKey,
                destinationName: invite.destinationName,
                scheduledFor: invite.scheduledFor
            )
        )

        let server = self.server
        Task {
            switch entry.kind {
            case .new: await server.create(invite, mode: entry.mode, flight: entry.flight)
            case .change: await server.update(invite)
            }
        }

        guard presentationStyle != .transcript, let conversation = activeConversation else { return }
        if entry.kind == .new { model.draft = BidePlanDraft() }
        render(for: conversation)
    }

    /// The sender ended the conversation's Bide from Messages. The app also
    /// processes the revocation, so this only makes it take effect sooner.
    private func ended(_ bideID: UUID) {
        let server = self.server
        Task { await server.leave(bideID) }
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

    private func accept(_ tile: BideTileMessage, mode: TravelMode, leaveAt: Date?, flight: FlightPlan?) {
        BideLog.info("action", "Accepting", ["bide": tile.invite.bideID.uuidString, "mode": mode.rawValue])
        if let flight { flightPlans.save(flight, for: tile.invite.bideID) }
        guard let conversation = activeConversation else {
            BideLog.error("action", "Accept without an active conversation")
            return
        }

        let answered = BideTileMessage(
            invite: tile.invite,
            answer: .accepted,
            leaveAt: leaveAt,
            senderName: profile.displayName
        )
        // Sent at once, replacing the invitation's bubble for everyone.
        send(
            answered,
            summary: "On the way to \(tile.invite.destinationName)",
            into: conversation,
            session: replySession(in: conversation)
        )

        // Joined here, before the app opens, so it opens on the bide with
        // everyone already in it. The app joins again, harmlessly, and starts
        // tracking. A slow network does not hold the app back for long.
        let server = self.server
        let invite = tile.invite
        Task { [weak self] in
            let joined = await Self.within(seconds: 5) {
                await server.join(invite, mode: mode, status: .accepted, createIfMissing: true, flight: flight)
            }
            BideLog.info("action", "Joined before opening the app", [
                "joined": String(joined ?? false),
                "timed_out": String(joined == nil),
            ])
            self?.open(answered.appURL(), action: .accept, mode: mode)
        }
    }

    /// The result of `work`, or `nil` if it takes longer than `seconds`.
    private static func within<T: Sendable>(
        seconds: Double,
        _ work: @escaping @Sendable () async -> T
    ) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await work() }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// Starts following a journey without inserting a watcher response into the thread.
    private func track(_ tile: BideTileMessage) {
        BideLog.info("action", "Tracking", ["bide": tile.invite.bideID.uuidString])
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
        BideLog.info("action", "Opening the app")
        extensionContext?.open(url) { opened in
            if !opened { BideLog.error("action", "Messages refused to open the app") }
        }
    }

    private func decline(_ tile: BideTileMessage) {
        BideLog.info("action", "Declining", ["bide": tile.invite.bideID.uuidString])
        guard let conversation = activeConversation else {
            BideLog.error("action", "Decline without an active conversation")
            return
        }

        let answered = BideTileMessage(
            invite: tile.invite,
            answer: .declined,
            senderName: profile.displayName
        )
        // Sent at once, replacing the invitation's bubble for everyone.
        send(
            answered,
            summary: "Can't make it to \(tile.invite.destinationName)",
            into: conversation,
            session: replySession(in: conversation)
        ) { [weak self] in
            self?.requestPresentationStyle(.compact)
        }

        // Recorded on the server too, so the sender's app can say so. There is
        // nothing to decline if the sender's bide was never created.
        let server = self.server
        let invite = tile.invite
        Task { await server.join(invite, mode: .walking, status: .declined, createIfMissing: false) }
    }

    // MARK: - Messages plumbing

    private func makeMessage(for tile: BideTileMessage, summary: String, session: MSSession) -> MSMessage {
        let message = MSMessage(session: session)
        message.url = tile.webURL()
        message.summaryText = summary
        message.layout = layout(for: tile)
        return message
    }

    /// Sends a message at once in `session`, replacing that session's bubble
    /// for everyone. Messages allows this only straight after a tap in the
    /// extension; if it refuses, the message is staged instead, so the answer
    /// is not lost.
    private func send(
        _ tile: BideTileMessage,
        summary: String,
        into conversation: MSConversation,
        session: MSSession,
        then completion: (() -> Void)? = nil
    ) {
        let message = makeMessage(for: tile, summary: summary, session: session)
        conversation.send(message) { error in
            if let error {
                let nsError = error as NSError
                BideLog.error("messages", "Send refused; staging instead", [
                    "domain": nsError.domain,
                    "code": String(nsError.code),
                ])
                DispatchQueue.main.async { conversation.insert(message, completionHandler: nil) }
            } else {
                BideLog.info("messages", "Sent tile", ["answer": tile.answer?.rawValue ?? "none"])
            }
            DispatchQueue.main.async { completion?() }
        }
    }

    /// Stages a message in `session` for the user to send; a message in an
    /// existing session replaces that session's bubble in the transcript.
    private func insert(
        _ tile: BideTileMessage,
        summary: String,
        into conversation: MSConversation,
        session: MSSession,
        then completion: (() -> Void)? = nil
    ) {
        let message = makeMessage(for: tile, summary: summary, session: session)

        conversation.insert(message) { error in
            if let error {
                let nsError = error as NSError
                BideLog.error("messages", "Insert failed", [
                    "domain": nsError.domain,
                    "code": String(nsError.code),
                ])
                assertionFailure("Failed to insert tile: \(error)")
            } else {
                BideLog.info("messages", "Inserted tile", ["answer": tile.answer?.rawValue ?? "none"])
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
        BideLog.info("action", "Handing off to the app", ["action": action.rawValue])
        extensionContext?.open(handOff) { [weak self] opened in
            guard opened else {
                BideLog.error("action", "Messages refused the hand-off", ["action": action.rawValue])
                return
            }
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

extension MSMessagesAppPresentationStyle {

    /// Name for diagnostics.
    var logName: String {
        switch self {
        case .compact: "compact"
        case .expanded: "expanded"
        case .transcript: "transcript"
        @unknown default: "unknown-\(rawValue)"
        }
    }
}

extension CGSize {

    /// "375x260", for diagnostics.
    var logDescription: String { "\(Int(width.rounded()))x\(Int(height.rounded()))" }
}
