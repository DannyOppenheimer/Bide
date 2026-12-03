import SwiftUI
import BideKit
import BideUI

/// Root view shared by compact and expanded Messages presentations.
struct ExtensionRootView: View {

    @Bindable var model: MessagesModel
    /// Whether Messages has provided its expanded presentation height.
    let isExpanded: Bool

    var body: some View {
        // An aligned overlay keeps oversized compact content anchored to the top.
        Color.clear
            .overlay(alignment: .topLeading) {
                screen
                    // Zero here, with a non-zero root, means the screen drew nothing.
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                        BideLog.info("ui", "Screen content laid out", [
                            "size": size.logDescription,
                            "screen": model.screen.logName,
                        ])
                    }
            }
            .clipped()
            .bideBackground()
            .preferredColorScheme(.dark)
            .animation(.easeOut(duration: 0.2), value: model.screen)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                BideLog.info("ui", "Root laid out", [
                    "size": size.logDescription,
                    "expanded": String(isExpanded),
                ])
            }
            .onAppear {
                BideLog.info("ui", "Root appeared", [
                    "screen": model.screen.logName,
                    "expanded": String(isExpanded),
                ])
            }
    }

    private var screen: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Keep the same mark across presentation heights.
            BideMark(.horizontal, dotDiameter: 9)

            switch model.screen {
            case .compose:
                if let staged = model.staged {
                    StagedNote(destinationName: staged.invite.destinationName)
                }
                expandable("Set up a Bide") {
                    BidePlanForm(
                        draft: $model.draft,
                        style: .send,
                        search: model.search,
                        flightContext: model.flightContext,
                        isBusy: model.isWorking
                    ) {
                        model.compose()
                    }
                }

            case .signInRequired:
                SignInRequiredScreen { model.onNeedsAccount?() }

            case .occupied(let occupying):
                OccupiedConversationScreen(
                    occupying: occupying,
                    change: model.unanswered(occupying.bideID).map { invite in
                        { model.beginChange(invite) }
                    },
                    openApp: { model.onNeedsApp?() },
                    end: { model.endOccupyingBide(occupying) }
                )

            case .change(let invite):
                expandable("Change this Bide") {
                    VStack(alignment: .leading, spacing: 12) {
                        BidePlanForm(
                            draft: $model.changeDraft,
                            style: .change,
                            search: model.search,
                            flightContext: model.flightContext,
                            isBusy: model.isWorking,
                            cancel: { model.cancelChange() }
                        ) {
                            model.sendChange(invite)
                        }

                        Text("Nobody has answered yet. The Bide in this chat is replaced with the new plan.")
                            .font(BideFont.caption)
                            .foregroundStyle(BideColor.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

            case .othersAnswer(let tile):
                OthersAnswerScreen(tile: tile) { model.onNeedsApp?() }

            case .respond(let tile):
                expandable("Answer this Bide") {
                    RespondScreen(model: model, tile: tile)
                }

            case .track(let tile):
                expandable("Track this Bide") {
                    TrackScreen(model: model, tile: tile)
                }

            case .status(let tile, let role):
                StatusScreen(
                    tile: tile,
                    role: role,
                    change: model.changeable(tile, role: role).map { invite in
                        { model.beginChange(invite) }
                    }
                )
            }
        }
        .padding(BideMetrics.gutter)
        // Preserve the screen's intrinsic height and clip compact overflow.
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    /// Uses one view identity at both heights, clipping and disabling the compact
    /// presentation instead of swapping view trees.
    private func expandable<Content: View>(
        _ label: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        // Let the form retain its natural height before the drawer clips it.
        content()
            .frame(maxWidth: .infinity, alignment: .topLeading)
            // Compact content is one target that requests expansion.
            .allowsHitTesting(isExpanded)
            .overlay {
                // The transparent expansion target has no visible transition.
                if !isExpanded {
                    Button { model.onNeedsRoom?() } label: {
                        Color.clear.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(label)
                }
            }
    }
}

/// Says a Bide is waiting in the input field: it counts once it is sent,
/// and sending again replaces it.
struct StagedNote: View {

    let destinationName: String

    var body: some View {
        Text("Your Bide to \(destinationName) is ready in the message field. Tap the send arrow to send it, or send a new one here to replace it.")
            .font(BideFont.caption)
            .foregroundStyle(BideColor.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Prompts anonymous users to create a durable account before sending.
struct SignInRequiredScreen: View {

    let action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Sign in to send a Bide")
                .font(BideFont.cardTitle)
                .foregroundStyle(BideColor.primaryText)

            Text("Sending needs an account, so the people you send to keep seeing your ETA. You can still accept a Bide someone sends you.")
                .font(BideFont.body)
                .foregroundStyle(BideColor.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            Button("Open Bide", action: action)
                .buttonStyle(.bidePrimary)
        }
    }
}

/// Confirms replacement when the conversation already contains an active Bide.
/// Only one tile may be active per conversation.
struct OccupiedConversationScreen: View {

    let occupying: SentInvite
    /// Changes the invitation in place; `nil` once someone has accepted it.
    let change: (() -> Void)?
    let openApp: () -> Void
    let end: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("This chat already has a Bide")
                .font(BideFont.cardTitle)
                .foregroundStyle(BideColor.primaryText)

            Text(occupying.destinationName)
                .font(BideFont.body)
                .foregroundStyle(BideColor.primaryText)

            Text(BideFormat.schedule(occupying.scheduledFor))
                .font(BideFont.caption)
                .foregroundStyle(BideColor.secondaryText)

            if let change {
                // Nothing exists on the server until someone accepts, so the
                // only copy of the plan is the tile, which is replaced here.
                Text("Nobody has answered yet, so you can still change where or when, or end it to send a new one.")
                    .font(BideFont.body)
                    .foregroundStyle(BideColor.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)

                Button("Change it", action: change)
                    .buttonStyle(.bidePrimary)
            } else {
                Text("Change where or when in the app, or end it here to send a new one. Ending removes everyone who joined or is tracking it.")
                    .font(BideFont.body)
                    .foregroundStyle(BideColor.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)

                Button("Edit it in Bide", action: openApp)
                    .buttonStyle(.bidePrimary)
            }

            Button("End it and start a new one", action: end)
                .buttonStyle(.bideSecondary)
        }
    }
}

/// Expanded response screen for an invitation recipient.
struct RespondScreen: View {

    @Bindable var model: MessagesModel
    let tile: BideTileMessage

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("How are you getting there?")
                .font(BideFont.prompt)
                .foregroundStyle(BideColor.secondaryText)

            TravelModeRow(selection: $model.replyMode)
                .onChange(of: model.replyMode) { _, _ in
                    model.startPreview(for: tile.invite.destination)
                }

            if model.replyMode == .flying {
                FlightDetailsSection(
                    flight: $model.replyFlight,
                    meetingAt: tile.invite.scheduledFor,
                    destination: tile.invite.destination,
                    context: model.flightContext
                )
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(BideFormat.schedule(tile.invite.scheduledFor))
                    .font(BideFont.body)
                    .foregroundStyle(BideColor.primaryText)
                if isEstimating {
                    HStack(spacing: 10) {
                        BideMarkLoader(dotDiameter: 4, color: BideColor.secondaryText)
                        Text("Working out how long it takes")
                            .font(BideFont.body)
                            .foregroundStyle(BideColor.secondaryText)
                    }
                    .transition(.opacity)
                } else {
                    Text(travelLine)
                        .font(BideFont.body)
                        .foregroundStyle(BideColor.primaryText)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.25), value: isEstimating)

            HStack(spacing: 12) {
                Button("Accept") { model.accept(tile) }
                    .buttonStyle(.bidePrimary)
                    .disabled(!model.canAccept(tile))
                    .opacity(model.canAccept(tile) ? 1 : 0.4)
                Button("Decline") { model.decline(tile) }
                    .buttonStyle(.bideSecondary)
            }
            .disabled(model.isWorking)
        }
    }

    /// Whether the travel-time preview is still being computed.
    private var isEstimating: Bool {
        model.replyMode.isGround && model.preview == nil && !model.previewFailed
    }

    /// Travel preview text, or the fallback when no estimate is available.
    private var travelLine: String {
        if model.replyMode == .flying {
            return "Flying to \(tile.invite.destinationName). Your flight sets your arrival."
        }
        if let preview = model.preview {
            return "\(BideFormat.duration(preview.travelTime)) to \(tile.invite.destinationName) from this location"
        }
        return "Heading to \(tile.invite.destinationName)"
    }
}

/// Screen for following another participant's solo journey.
struct TrackScreen: View {

    @Bindable var model: MessagesModel
    let tile: BideTileMessage

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("\(who) is going to \(tile.invite.destinationName)")
                .font(BideFont.prompt)
                .foregroundStyle(BideColor.primaryText)
                .fixedSize(horizontal: false, vertical: true)

            Text(BideFormat.soloSchedule(tile.invite.scheduledFor))
                .font(BideFont.body)
                .foregroundStyle(BideColor.primaryText)

            // Clarify that tracking does not create or publish the viewer's journey.
            Text("You'll see their ETA in your Bides. You're not going along, so nothing of yours is tracked or shared.")
                .font(BideFont.caption)
                .foregroundStyle(BideColor.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            Button("Start tracking") { model.track(tile) }
                .buttonStyle(.bidePrimary)
                .disabled(model.isWorking)
        }
    }

    private var who: String { tile.senderName ?? BideFormat.anonymousName }
}

/// Another participant's answer, shown to the person who sent the invitation.
struct OthersAnswerScreen: View {

    let tile: BideTileMessage
    let openApp: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(headline)
                .font(BideFont.cardTitle)
                .foregroundStyle(BideColor.primaryText)
                .fixedSize(horizontal: false, vertical: true)

            Text(detail)
                .font(BideFont.body)
                .foregroundStyle(BideColor.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            if tile.answer != .declined {
                Button("Open Bide", action: openApp)
                    .buttonStyle(.bidePrimary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var who: String { tile.senderName ?? BideFormat.anonymousName }

    private var headline: String {
        tile.answer == .declined
            ? "\(who) can't make it"
            : "\(who) is going to \(tile.invite.destinationName)"
    }

    private var detail: String {
        tile.answer == .declined
            ? BideFormat.schedule(tile.invite.scheduledFor)
            : "Their ETA is in your Bides."
    }
}

/// Status for the local user's tile or an invitation already answered.
struct StatusScreen: View {

    let tile: BideTileMessage
    let role: ParticipantRole
    /// Changes the local user's own invitation while nobody has answered it.
    var change: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(headline)
                .font(BideFont.cardTitle)
                .foregroundStyle(BideColor.primaryText)
            Text(detail)
                .font(BideFont.body)
                .foregroundStyle(BideColor.secondaryText)

            if let change {
                Button("Change it", action: change)
                    .buttonStyle(.bideSecondary)
                    .padding(.top, 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var headline: String {
        switch tile.answer {
        case .declined: "You denied this request"
        case .watching: "You're tracking \(tile.senderName ?? BideFormat.anonymousName)"
        case .accepted, .arrived: "You're going to \(tile.invite.destinationName)"
        case .invited, .none:
            if tile.isTrackingInvite {
                "You're going to \(tile.invite.destinationName)"
            } else {
                role.isWaitingOnOtherParticipant
                    ? "Waiting for a reply"
                    : "Meet at \(tile.invite.destinationName)"
            }
        }
    }

    private var detail: String {
        switch tile.answer {
        case .declined:
            "They'll see that you can't make it."
        case .watching:
            "Their ETA to \(tile.invite.destinationName) is in your Bides. Nothing of yours is shared."
        case .accepted, .arrived:
            tile.leaveAt.map { "Leave at \(BideFormat.time($0)). Bide is tracking your ETA." }
                ?? "Bide is tracking your ETA."
        case .invited, .none:
            tile.isTrackingInvite
                ? BideFormat.soloSchedule(tile.invite.scheduledFor)
                : BideFormat.schedule(tile.invite.scheduledFor)
        }
    }
}

/// Static transcript bubble rendered by Messages without external requests.
struct TranscriptView: View {

    let tile: BideTileMessage
    let senderName: String?
    let role: ParticipantRole
    /// This device's answer to this exact version of the invitation.
    let localAnswer: LocalAnswer?
    /// Whether the invitation was sent from this device.
    let isSentFromHere: Bool
    /// Opens the tile in the expanded extension.
    let open: () -> Void

    var body: some View {
        // Redraw only at departure and schedule boundaries so transcript text expires correctly.
        TimelineView(.explicit(redraws)) { context in
            BideTileView.transcript(
                invite: tile.invite,
                senderName: senderName,
                role: role,
                answer: localAnswer?.status ?? tile.answer,
                leaveAt: localAnswer?.leaveAt ?? tile.leaveAt,
                mode: localAnswer?.mode,
                isTrackingInvite: tile.isTrackingInvite,
                // A reply from someone else describes them, unless this
                // device has answered too.
                answerIsMine: localAnswer != nil || role != .recipient,
                canAnswer: !isSentFromHere,
                now: context.date
            )
        }
        .padding(.horizontal, 2)
        .preferredColorScheme(.dark)
        // A live layout delivers taps to this view rather than to Messages, so
        // nothing opens the tile unless the view asks for it.
        .contentShape(Rectangle())
        .onTapGesture {
            guard !tile.invite.hasEnded() else { return }
            open()
        }
        .accessibilityAddTraits(.isButton)
    }

    /// Explicit redraw dates beginning with now, followed by future departure
    /// and schedule boundaries.
    private var redraws: [Date] {
        let now = Date()
        let ahead = [
            localAnswer?.leaveAt ?? tile.leaveAt,
            tile.invite.scheduledFor,
            // Redraw at expiry so the tile switches to its collapsed state.
            tile.invite.endsAt,
        ]
            .compactMap { $0 }
            .filter { $0 > now }
            .sorted()
        return [now] + ahead
    }
}
