import Foundation
import BideKit

/// Shared service instances for the container app.
struct BideBackend {

    let auth: BideAuthProvider
    let api: any BideAPI

    /// Shared backend that reuses one authenticated session cache.
    static let shared = BideBackend()

    private init() {
        let configuration = SupabaseConfiguration.production
        // The session lives in the App Group's keychain so the Messages
        // extension can act for the same account. The app alone moves a token
        // saved by an earlier build into it.
        let auth = BideAuthProvider(
            configuration: configuration,
            store: KeychainTokenStore.shared(adoptingUnsharedItem: true)
        )
        self.auth = auth
        self.api = SupabaseAPIClient(configuration: configuration, sessionProvider: auth)
    }
}
