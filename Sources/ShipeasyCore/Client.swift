import Foundation

// URLSession/URLRequest live in FoundationNetworking on non-Apple platforms (Linux).
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Native mobile client (iOS / macOS / tvOS / watchOS)
//
// `ShipeasyClient` holds a **public client key** (safe to ship), one device
// user, and the modules the app configured. Feature reads (`getFlag`,
// `universe(_:)`, `track`, `t`, `see`) are declared by the module targets as
// extensions on this actor; core holds only shared infrastructure — key, URLs,
// env, the network gate, telemetry, internal error reporting, the persisted
// device `anonymous_id`, the bound user, the `/collect` transport and the
// module registry. A missing module never breaks a read: its API warns once and
// returns the not-ready default (Modules.swift).
//
// The device `anonymous_id` is persisted (via `AnonymousStore`, `UserDefaults`
// by default) so a logged-out visitor buckets **identically across app
// launches** — without persistence a fresh UUID every launch silently
// re-buckets every fractional rollout and experiment.
//
//     configureClient(clientKey: "pk_live_…", modules: [FlagsModule()])
//     await shipeasyClient()?.identify(["user_id": "u_123"])
//     let on = await shipeasyClient()?.getFlag("new_checkout") ?? false

/// Persistent, platform-scoped storage for the device's stable anonymous
/// bucketing id (the cross-SDK `__se_anon_id`). The id must survive app
/// launches, or a logged-out user re-buckets every fractional rollout on every
/// cold start. `get`/`set` are synchronous and best-effort — a throwing or slow
/// backing store must degrade gracefully, never crash a read.
///
/// The default `UserDefaultsAnonymousStore` covers most apps. Supply your own to
/// back the id with the Keychain (survives reinstalls), an app-group container
/// (shared with extensions), or an in-memory map (tests):
///
/// ```swift
/// struct KeychainAnonStore: AnonymousStore {
///     func get(_ key: String) -> String? { Keychain.read(key) }
///     func set(_ key: String, _ value: String) { Keychain.write(key, value) }
/// }
/// configureClient(clientKey: "pk_live_…", store: KeychainAnonStore())
/// ```
public protocol AnonymousStore: Sendable {
    /// The stored value for `key`, or `nil` when absent/unreadable.
    func get(_ key: String) -> String?
    /// Persist `value` under `key`. Best-effort — failures must be swallowed.
    func set(_ key: String, _ value: String)
}

/// Default `AnonymousStore` backed by `UserDefaults` (available on every Apple
/// platform, and via swift-corelibs-foundation on Linux). Persists across app
/// launches; cleared on app uninstall. Use a Keychain-backed store if you need
/// the id to survive reinstalls.
public struct UserDefaultsAnonymousStore: AnonymousStore {
    private let defaults: UserDefaults
    public init(_ defaults: UserDefaults = .standard) { self.defaults = defaults }
    public func get(_ key: String) -> String? { defaults.string(forKey: key) }
    public func set(_ key: String, _ value: String) { defaults.set(value, forKey: key) }
}

/// The native mobile client handle. Holds a public client key, one device user,
/// and the modules you configured. Construct once per app (usually via
/// `configureClient(clientKey:modules:)`) and read it back with
/// ``shipeasyClient()``. Reads are `async` because the type is an `actor`, but
/// they never touch the network — they serve the cache.
public actor ShipeasyClient {
    /// The HTTP seam. Defaults to `URLSession.seData`; tests inject a stub. Kept
    /// separate from `URLSession` so a hermetic test needs no `URLProtocol`.
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    package nonisolated let clientKey: String
    package nonisolated let baseURL: URL
    package nonisolated let env: String
    package nonisolated let store: AnonymousStore
    package nonisolated let transport: Transport
    package nonisolated let telemetry: Telemetry
    package nonisolated let privateAttributes: [String]
    /// Master egress gate. When `false` the client is fully offline: no
    /// `/sdk/evaluate`, no `/collect` (track/exposure/see), no telemetry — reads
    /// serve the cache / supplied defaults. Env-derived default: ON in production,
    /// OFF everywhere else (see ``isProductionEnv(_:)``).
    package nonisolated let networkEnabled: Bool
    /// The configured modules' state, in registration order. Immutable after init.
    package nonisolated let modules: ModuleRegistry

    /// The stable, persisted anonymous bucketing id — resolved once at init from
    /// the store (or freshly minted + written back on first launch).
    public let anonymousId: String

    package private(set) var userId: String?
    package private(set) var userAttributes: [String: Any] = [:]

    /// Build a client that runs exactly `modules`.
    ///
    /// `modules` is the explicit list of features this client serves —
    /// `[FlagsModule(), ErrorsModule()]`. Only listed modules make network
    /// calls; an API whose module is not listed logs one warning and returns
    /// its default. `[]` is a valid (identity-only) client. The `Shipeasy`
    /// barrel adds an initializer without `modules:` that registers every
    /// module.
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
        modules: [any ShipeasyModule]
    ) {
        self.clientKey = clientKey
        self.baseURL = baseURL
        self.env = env
        self.store = store
        self.privateAttributes = privateAttributes
        // Environment-derived egress defaults. In production both network and
        // telemetry are ON; outside production both are OFF so an app embedding
        // the SDK never phones home from a dev machine or CI. An explicitly-passed
        // value ALWAYS overrides the env default.
        let prod = isProductionEnv(env)
        let netOn = isNetworkEnabled ?? prod
        self.networkEnabled = netOn
        // `isTrackingEnabled` reuses the telemetry on/off machinery: nil ⇒ track
        // in production only; explicit value overrides. Telemetry is additionally
        // forced OFF whenever the master network switch is OFF (fully offline).
        let trackingOn = netOn && (isTrackingEnabled ?? prod)
        let resolvedTransport: Transport = transport ?? { req in
            let (data, response) = try await session.seData(for: req)
            // corelibs-foundation (Linux) has no HTTPURLResponse() initializer,
            // and a non-HTTP response is unusable anyway — surface it as an error.
            guard let http = response as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            return (data, http)
        }
        self.transport = resolvedTransport
        // Resolve the stable device anon id: adopt the persisted one if valid,
        // else mint a fresh UUID and write it back for the next launch. This is
        // the whole point of the client SDK — bucketing stability across launches.
        let key = AnonId.cookie
        if let existing = store.get(key), AnonId.isValid(existing) {
            self.anonymousId = existing
        } else {
            let minted = AnonId.mint()
            store.set(key, minted)
            self.anonymousId = minted
        }
        // Per-evaluation usage telemetry, tagged `client` so usage is metered on
        // the client path. Env-derived default (see above): on in prod, off
        // elsewhere; forced off when the network master switch is off.
        self.telemetry = Telemetry(
            endpoint: telemetryURL, sdkKey: clientKey, side: "client",
            env: env, disabled: !trackingOn, session: session
        )
        self.modules = ModuleRegistry(modules, context: ModuleContext(
            clientKey: clientKey,
            baseURL: baseURL,
            env: env,
            store: store,
            transport: resolvedTransport,
            networkEnabled: netOn,
            privateAttributes: privateAttributes
        ))
        // Wire the internal self-monitoring channel (SDK-own-bug reporting to
        // Shipeasy's own project), tagged `client`. Inert until the ingest key is
        // baked; gated on the network switch so an offline / hermetic client
        // stays fully silent.
        InternalReport.shared.setContext(
            side: "client", sdkVersion: SDK_VERSION, enabled: netOn
        )
        // Register as the default client backing the package-level see() funcs
        // (last constructed wins — the client-SDK analog of TS's shipeasy({key})).
        DefaultClientBox.shared.set(self)
    }

    /// True when `name` (`"flags"`, `"experiments"`, `"events"`, `"errors"`,
    /// `"i18n"`) is configured on this client.
    nonisolated public func hasModule(_ name: String) -> Bool {
        modules.has(name)
    }

    // MARK: - Identity

    /// Bind the current device user and refresh assignments over the network.
    ///
    /// Pass the user's attribute map — `["user_id": "u_123", "plan": "pro"]`. The
    /// persisted `anonymous_id` is always attached, so a signed-in user is still
    /// tied to the same device identity. Call this at launch (with `[:]` for a
    /// logged-out visitor), on login, and whenever targeting attributes change.
    /// Awaiting it guarantees the first reads see the evaluated assignments.
    public func identify(_ user: [String: Any] = [:]) async {
        userAttributes = user
        if let uid = user["user_id"], !"\(uid)".isEmpty {
            userId = "\(uid)"
        }
        await refresh()
        // Best-effort identity beacon so the edge can stitch anon → user_id.
        if let userId {
            send(event: [
                "type": "identify",
                "user_id": userId,
                "anonymous_id": anonymousId,
                "ts": Int(Date().timeIntervalSince1970 * 1000),
            ])
        }
    }

    /// Clear the signed-in user (logout) while keeping the stable device
    /// `anonymous_id`, then re-evaluate as an anonymous visitor.
    public func reset() async {
        userId = nil
        userAttributes = [:]
        await refresh()
    }

    /// Force a re-evaluation for the currently-bound user without changing
    /// identity — e.g. to pick up a just-published flag change.
    public func refreshAssignments() async {
        await refresh()
    }

    // MARK: - Local overrides (devtools + tests)
    //
    // The setters live with their modules (`overrideFlag` / `overrideConfig` in
    // ShipeasyFlags, `overrideExperiment` in ShipeasyExperiments). These
    // module-agnostic helpers fan out to whichever modules are configured.

    /// Remove a single override. `kind` is `"flag"`, `"config"`, or `"experiment"`.
    public func removeOverride(kind: String, name: String) {
        for entry in modules.ordered { entry.state.removeOverride(kind: kind, name: name) }
    }

    /// Drop every programmatic override set via the `override*` methods.
    public func clearOverrides() {
        for entry in modules.ordered { entry.state.clearOverrides() }
    }

    /// A snapshot of the current override store, shaped for the devtools overlay:
    /// `flags` (name → Bool), `configs` (name → value), `experiments` (name →
    /// forced group). A forced-absent config surfaces as `NSNull`. The three
    /// keys are always present (empty when their module is not configured).
    public func overridesSnapshot() -> [String: Any] {
        var snapshot: [String: Any] = [
            "flags": [String: Bool](),
            "configs": [String: Any](),
            "experiments": [String: String](),
        ]
        for entry in modules.ordered { entry.state.snapshotOverrides(into: &snapshot) }
        return snapshot
    }

    // MARK: - Shared internals for modules

    /// The identity map sent to `/sdk/evaluate`: bound attributes plus the
    /// persisted anon id (and the resolved user id when signed in).
    package func evaluateUser() -> [String: Any] {
        var u = userAttributes
        u["anonymous_id"] = anonymousId
        if let userId { u["user_id"] = userId }
        return u
    }

    /// `props` without the configured private attributes.
    package func stripPrivate(_ props: [String: Any]) -> [String: Any] {
        guard !privateAttributes.isEmpty else { return props }
        return props.filter { !privateAttributes.contains($0.key) }
    }

    /// Run every configured module's identify hook (the release state's
    /// `/sdk/evaluate`). Fully offline (env-derived default outside prod, or
    /// explicit opt-out): no module touches the network.
    private func refresh() async {
        guard networkEnabled else { return }
        for entry in modules.ordered { await entry.state.onIdentify(self) }
    }

    /// Fire-and-forget one event to `/collect` with the client key. No-op when
    /// the network master switch is off (track / exposure / identify / see all
    /// route through here, so this one gate keeps the client fully offline).
    package func send(event: [String: Any]) {
        guard networkEnabled else { return }
        let body: [String: Any] = ["events": [event]]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        let url = baseURL.appendingPathComponent("/collect")
        let key = clientKey
        let transport = self.transport
        Task {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.httpBody = data
            req.setValue(key, forHTTPHeaderField: "X-SDK-Key")
            req.setValue("text/plain", forHTTPHeaderField: "Content-Type")
            _ = try? await transport(req)
        }
    }
}

// MARK: - Package-global client front door

/// Process-wide holder for the single ``ShipeasyClient`` built by
/// `configureClient(...)`. First-config-wins.
final class ClientGlobal: @unchecked Sendable {
    static let shared = ClientGlobal()
    private let lock = NSLock()
    private var client: ShipeasyClient?

    func configureOnce(_ build: () -> ShipeasyClient) -> (ShipeasyClient, Bool) {
        lock.lock(); defer { lock.unlock() }
        if let client { return (client, false) }
        let c = build()
        client = c
        return (c, true)
    }

    func current() -> ShipeasyClient? {
        lock.lock(); defer { lock.unlock() }
        return client
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        client = nil
    }
}

/// Thread-safe holder for the default ``ShipeasyClient`` backing package-level
/// helpers such as `see(...)`. Last constructed client wins.
package final class DefaultClientBox: @unchecked Sendable {
    package static let shared = DefaultClientBox()
    private let lock = NSLock()
    private weak var client: ShipeasyClient?

    package func set(_ c: ShipeasyClient?) {
        lock.lock(); defer { lock.unlock() }
        client = c
    }

    package func get() -> ShipeasyClient? {
        lock.lock(); defer { lock.unlock() }
        return client
    }
}

/// Configure the package-global native client with an explicit module list and
/// kick off an initial anonymous evaluation (when flags or experiments are
/// configured) so reads resolve before an explicit
/// ``ShipeasyClient/identify(_:)``.
///
/// ```swift
/// import ShipeasyCore
/// import ShipeasyFlags
/// import ShipeasyErrors
///
/// configureClient(clientKey: "pk_live_…", modules: [FlagsModule(), ErrorsModule()])
/// ```
///
/// First-config-wins: the first call builds the client; later calls return the
/// already-built one. Call this once at app launch with your **public client
/// key** (never a server key — a server key must never ship in an app binary).
/// The device `anonymous_id` is resolved from `store` (``UserDefaults`` by
/// default) and persisted, so a logged-out user buckets identically across
/// launches. With the `Shipeasy` barrel, the same call without `modules:`
/// registers every module.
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
    modules: [any ShipeasyModule]
) -> ShipeasyClient {
    let (client, fresh) = ClientGlobal.shared.configureOnce {
        ShipeasyClient(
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
            modules: modules
        )
    }
    if fresh {
        // Fire-and-forget an anonymous evaluation so `getFlag(...)` resolves for
        // logged-out users without an explicit identify(). Without flags or
        // experiments configured this makes no request.
        Task { await client.identify([:]) }
        // Launch hooks (i18n prefetches a named profile's strings).
        for entry in client.modules.ordered { entry.state.onConfigured(client) }
    }
    return client
}

/// The client built by `configureClient(...)`, or `nil` if not yet configured.
public func shipeasyClient() -> ShipeasyClient? {
    ClientGlobal.shared.current()
}

/// Drop the package-global client. Tests only.
public func resetClientConfig() {
    ClientGlobal.shared.reset()
}
