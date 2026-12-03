import Foundation
import BideKit

/// The server writes the extension makes, as the account signed in to the app.
///
/// Only in the foreground, in direct response to a tap, and with the session
/// the app keeps in the App Group's keychain. It never creates an account
/// (`allowsNewIdentity: false`) and never does background work. Whatever it
/// cannot do, because there is no session or no network, the container app
/// does the next time it runs, from the pending and sent records the
/// extension keeps as before.
struct ExtensionServer: Sendable {

    private let api: any BideAPI

    init() {
        let configuration = SupabaseConfiguration.production
        let auth = BideAuthProvider(
            configuration: configuration,
            store: KeychainTokenStore.shared(adoptingUnsharedItem: false),
            allowsNewIdentity: false
        )
        api = SupabaseAPIClient(configuration: configuration, sessionProvider: auth)
    }

    /// Creates the bide for an invitation the sender has just sent, with the
    /// sender in it, so whoever accepts finds them there.
    /// - Parameter flight: The sender's flight, when they are flying.
    @discardableResult
    func create(_ invite: BideInvite, mode: TravelMode, flight: FlightPlan? = nil) async -> Bool {
        do {
            _ = try await api.createBide(invite, mode: mode, isSolo: false)
            BideLog.info("server", "Created bide on sending", ["bide": invite.bideID.uuidString])
            await setFlight(flight, in: invite.bideID)
            return true
        } catch APIError.conflict {
            // Someone accepted before this landed and created it; join it.
            return await join(invite, mode: mode, status: .accepted, createIfMissing: false, flight: flight)
        } catch {
            BideLog.error("server", "Create on sending failed", ["error": error.logSummary])
            return false
        }
    }

    /// Joins, answers or declines.
    /// - Parameter createIfMissing: Create the bide if the sender's device has
    ///   not, as for a tile sent by an older version.
    @discardableResult
    func join(
        _ invite: BideInvite,
        mode: TravelMode,
        status: ParticipantStatus,
        createIfMissing: Bool,
        flight: FlightPlan? = nil
    ) async -> Bool {
        do {
            _ = try await api.joinBide(bideID: invite.bideID, mode: mode, status: status)
            BideLog.info("server", "Answered", ["bide": invite.bideID.uuidString, "status": status.rawValue])
            await setFlight(flight, in: invite.bideID)
            return true
        } catch APIError.notFound {
            guard createIfMissing else {
                BideLog.notice("server", "Nothing to answer yet", ["bide": invite.bideID.uuidString])
                return false
            }
            do {
                _ = try await api.createBide(invite, mode: mode, isSolo: false)
                BideLog.info("server", "Created bide on accepting", ["bide": invite.bideID.uuidString])
                await setFlight(flight, in: invite.bideID)
                return true
            } catch {
                BideLog.error("server", "Create on accepting failed", ["error": error.logSummary])
                return false
            }
        } catch {
            BideLog.error("server", "Answer failed", [
                "status": status.rawValue,
                "error": error.logSummary,
            ])
            return false
        }
    }

    /// Sets the flight on the caller's new row, as part of the same tap. If it
    /// fails, the app sends it from `FlightPlanStore` on its next refresh.
    private func setFlight(_ flight: FlightPlan?, in bideID: UUID) async {
        guard let flight else { return }
        do {
            try await api.updateMyFlight(bideID: bideID, plan: flight)
            // Never the number itself: see "Never log" in CLAUDE.md.
            BideLog.info("server", "Set flight", ["bide": bideID.uuidString])
        } catch {
            BideLog.error("server", "Setting the flight failed", ["error": error.logSummary])
        }
    }

    /// Applies a changed plan to a bide nobody has answered yet.
    @discardableResult
    func update(_ invite: BideInvite) async -> Bool {
        do {
            _ = try await api.updateBide(
                bideID: invite.bideID,
                destination: invite.destination,
                scheduledFor: invite.scheduledFor
            )
            BideLog.info("server", "Updated bide", ["bide": invite.bideID.uuidString])
            return true
        } catch {
            BideLog.error("server", "Update failed", ["error": error.logSummary])
            return false
        }
    }

    /// Takes the sender out of a bide they ended from Messages.
    func leave(_ bideID: UUID) async {
        do {
            try await api.leaveBide(bideID: bideID)
            BideLog.info("server", "Left bide", ["bide": bideID.uuidString])
        } catch {
            BideLog.error("server", "Leave failed", ["error": error.logSummary])
        }
    }
}
