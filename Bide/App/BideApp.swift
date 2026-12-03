import Foundation
import SwiftUI
import BideKit
import BideUI

@main
struct BideApp: App {

    /// Receives the APNs device token and background pushes.
    @UIApplicationDelegateAdaptor(BideAppDelegate.self) private var appDelegate
    @State private var auth: AuthController
    @State private var store: BideStore

    init() {
        // First, so everything after it, including a crash, is on record.
        BideLog.configure(.app)
        let backend = BideBackend.shared
        _auth = State(initialValue: AuthController(auth: backend.auth, api: backend.api))
        _store = State(
            initialValue: BideStore(
                api: backend.api,
                // Only the container app is entitled to track location in the background.
                eta: MapKitETAEngine(locations: LocationService(background: true))
            )
        )
    }

    var body: some Scene {
        WindowGroup {
            RootView(auth: auth, store: store)
        }
    }
}

/// Chooses the authenticated root screen and handles incoming invitation links.
struct RootView: View {

    let auth: AuthController
    let store: BideStore

    /// Link deferred until authentication completes.
    @State private var pendingURL: URL?

    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if auth.hasOnboarded, let session = auth.session {
                HomeView(store: store, auth: auth)
                    .task(id: session.userID) {
                        store.start(userID: session.userID)
                        // Registered per account, so pushes reach whoever is signed in.
                        PushController.shared.onChange = { [store] in await store.refresh() }
                        PushController.shared.start(api: BideBackend.shared.api)
                        if let url = pendingURL {
                            pendingURL = nil
                            await store.handle(url: url)
                        }
                    }
            } else {
                SignInView(auth: auth)
            }
        }
        .task {
            // Temporary debug reset must run before session restoration.
            // Remove with `DevBuildReset`; see design/dev-build-reset.md.
            #if DEBUG
            await DevBuildReset.runIfNeeded(auth: auth)
            #endif

            await auth.restore()
        }
        // Every way out of an account (sign-out, back to sign-in) ends here.
        .onChange(of: auth.session?.userID) { _, userID in
            if userID == nil { store.stop() }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            BideLog.info("lifecycle", "Scene phase", ["phase": String(describing: phase)])
            // Sends the app's events and anything the extension could not.
            if phase != .inactive { BideLog.flushSoon(after: 1) }
        }
        .onOpenURL { url in
            receive(url)
        }
        // Universal Links may arrive as browsing-web user activities.
        .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
            guard let url = activity.webpageURL else { return }
            receive(url)
        }
    }

    private func receive(_ url: URL) {
        // Never the query: invitation links carry the destination's coordinates.
        BideLog.info("links", "Received link", [
            "scheme": url.scheme ?? "",
            "host": url.host() ?? "",
            "path": url.path(),
            "signed_in": String(auth.session != nil),
        ])
        // Defer links until the container app has an authenticated identity.
        guard auth.session != nil else {
            pendingURL = url
            return
        }
        Task { await store.handle(url: url) }
    }
}
