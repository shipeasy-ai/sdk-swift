import Foundation

// URLSession lives in FoundationNetworking on non-Apple platforms (Linux).
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - The full barrel
//
// `import Shipeasy` keeps every pre-modular integration working unchanged: it
// re-exports core and every module, and adds `configureClient(clientKey:)` /
// `ShipeasyClient(clientKey:)` overloads WITHOUT `modules:` that register all
// of them. To ship less code, depend on `ShipeasyCore` plus the module
// products you use and pass `modules:` explicitly (docs/pages/modules.md).

@_exported import ShipeasyCore
@_exported import ShipeasyFlags
@_exported import ShipeasyExperiments
@_exported import ShipeasyEvents
@_exported import ShipeasyErrors
@_exported import ShipeasyI18n

/// Every module, with i18n configured from the pre-modular options.
func allModules(profile: String?, cdnBaseURL: URL, i18nCacheTTL: TimeInterval) -> [any ShipeasyModule] {
    [
        FlagsModule(),
        ExperimentsModule(),
        EventsModule(),
        ErrorsModule(),
        I18nModule(profile: profile, cdnBaseURL: cdnBaseURL, cacheTTL: i18nCacheTTL),
    ]
}

extension ShipeasyClient {
    /// Build a client with every module registered (the barrel default). i18n
    /// options map onto ``I18nModule``. Pass `modules:` instead (the core
    /// initializer) to run fewer.
    public init(
        clientKey: String,
        baseURL: URL = URL(string: "https://api.shipeasy.ai")!,
        env: String = "prod",
        session: URLSession = .shared,
        isNetworkEnabled: Bool? = nil,
        isTrackingEnabled: Bool? = nil,
        telemetryURL: String = "https://t.shipeasy.ai",
        store: AnonymousStore = UserDefaultsAnonymousStore(),
        privateAttributes: [String] = [],
        transport: Transport? = nil,
        profile: String? = nil,
        cdnBaseURL: URL = URL(string: "https://cdn.shipeasy.ai")!,
        i18nCacheTTL: TimeInterval = 60
    ) {
        self.init(
            clientKey: clientKey,
            baseURL: baseURL,
            env: env,
            session: session,
            isNetworkEnabled: isNetworkEnabled,
            isTrackingEnabled: isTrackingEnabled,
            telemetryURL: telemetryURL,
            store: store,
            privateAttributes: privateAttributes,
            transport: transport,
            modules: allModules(profile: profile, cdnBaseURL: cdnBaseURL, i18nCacheTTL: i18nCacheTTL)
        )
    }
}

/// Configure the package-global native client with **every** module (the
/// barrel default) and kick off an initial anonymous evaluation so flags
/// resolve before an explicit ``ShipeasyClient/identify(_:)``.
///
/// First-config-wins: the first call builds the client; later calls return the
/// already-built one. Call this once at app launch with your **public client
/// key** (never a server key — a server key must never ship in an app binary).
///
/// i18n rides the same call — there is no separate i18n init: `profile`
/// (`"ru:prod"`; default: the project's default profile) is what
/// ``ShipeasyClient/t(_:fallback:_:profile:)`` translates from, fetched from
/// `cdnBaseURL` and cached for `i18nCacheTTL` seconds.
///
/// To run fewer modules, pass `modules:` (the core overload):
/// `configureClient(clientKey: "pk_live_…", modules: [FlagsModule(), ErrorsModule()])`.
@discardableResult
public func configureClient(
    clientKey: String,
    baseURL: URL = URL(string: "https://api.shipeasy.ai")!,
    env: String = "prod",
    session: URLSession = .shared,
    isNetworkEnabled: Bool? = nil,
    isTrackingEnabled: Bool? = nil,
    telemetryURL: String = "https://t.shipeasy.ai",
    store: AnonymousStore = UserDefaultsAnonymousStore(),
    privateAttributes: [String] = [],
    transport: ShipeasyClient.Transport? = nil,
    profile: String? = nil,
    cdnBaseURL: URL = URL(string: "https://cdn.shipeasy.ai")!,
    i18nCacheTTL: TimeInterval = 60
) -> ShipeasyClient {
    ShipeasyCore.configureClient(
        clientKey: clientKey,
        baseURL: baseURL,
        env: env,
        session: session,
        isNetworkEnabled: isNetworkEnabled,
        isTrackingEnabled: isTrackingEnabled,
        telemetryURL: telemetryURL,
        store: store,
        privateAttributes: privateAttributes,
        transport: transport,
        modules: allModules(profile: profile, cdnBaseURL: cdnBaseURL, i18nCacheTTL: i18nCacheTTL)
    )
}
