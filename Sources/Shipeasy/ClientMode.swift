import Foundation

// URLSession/URLRequest live in FoundationNetworking on non-Apple platforms (Linux).
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Native mobile client (iOS / macOS / tvOS / watchOS)
//
// The `configure(apiKey:)` / `Client(user)` front door above is the SERVER SDK:
// it holds a **server** key, pulls the raw rules blobs (`GET /sdk/flags` +
// `/sdk/experiments`) and evaluates them locally. That model is wrong for a
// shipped app — a server key must never be embedded in an app binary, and the
// edge forbids client keys from the blob routes (they are `requireKey("server")`).
//
// `ShipeasyClient` is the CLIENT SDK for that case. It holds a **public client
// key** (safe to ship), evaluates a single device user server-side over
// `POST /sdk/evaluate`, and caches the returned assignments. Reads are cheap
// local lookups against that cache. Crucially it persists the device's
// `anonymous_id` (via `AnonymousStore`, `UserDefaults` by default) so a
// logged-out visitor buckets **identically across app launches** — without
// persistence a fresh UUID every launch silently re-buckets every fractional
// rollout and experiment.
//
//     configureClient(clientKey: "pk_live_…")          // once, at app launch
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
/// and the cached assignments from the last `POST /sdk/evaluate`. Construct once
/// per app (usually via ``configureClient(clientKey:baseURL:env:session:isNetworkEnabled:isTrackingEnabled:telemetryURL:store:privateAttributes:transport:profile:cdnBaseURL:i18nCacheTTL:)``
/// and read back with ``shipeasyClient()``). Reads are `async` because the type
/// is an `actor`, but they never touch the network — they serve the cache.
public actor ShipeasyClient {
    /// The HTTP seam. Defaults to `URLSession.seData`; tests inject a stub. Kept
    /// separate from `URLSession` so a hermetic test needs no `URLProtocol`.
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private let clientKey: String
    private let baseURL: URL
    private let env: String
    private let store: AnonymousStore
    private let transport: Transport
    private let telemetry: Telemetry
    private let privateAttributes: [String]
    /// Master egress gate. When `false` the client is fully offline: no
    /// `/sdk/evaluate`, no `/collect` (track/exposure/see), no telemetry — reads
    /// serve the cache / supplied defaults. Env-derived default: ON in production,
    /// OFF everywhere else (see ``isProductionEnv(_:)``).
    private let networkEnabled: Bool

    /// The stable, persisted anonymous bucketing id — resolved once at init from
    /// the store (or freshly minted + written back on first launch).
    public let anonymousId: String

    /// Published i18n strings, per profile. Lock-guarded outside the actor so
    /// ``t(_:fallback:_:profile:)`` is synchronous (see I18n.swift).
    nonisolated let i18n: I18nStore

    private var userId: String?
    private var userAttributes: [String: Any] = [:]

    private var flags: [String: Bool] = [:]
    private var configs: [String: Any] = [:]
    private var experiments: [String: CachedExperiment] = [:]
    /// Per-universe param defaults (`name → default map`) from the cached
    /// response, so ``universe(_:)`` resolves `get(field)` to the universe default
    /// even when the unit is not enrolled in any experiment there.
    private var universes: [String: [String: Any]] = [:]
    private var killswitches: [String: Any] = [:]
    /// Opaque sticky-bucketing state echoed back to the edge on each evaluate so
    /// enrolled units stay pinned to their variant across allocation changes.
    private var sticky: [String: Any] = [:]
    private var ready = false

    // Programmatic overrides (Statsig-style): force a flag / config / experiment to
    // a value on the spot. They WIN over the cached `/sdk/evaluate` assignments and
    // skip exposure logging — an explicit in-code (or devtools) decision. The native
    // devtools overlay drives these live over the RN bridge, so a forced variant
    // takes effect without a reload. Cleared by ``clearOverrides()``.
    private var flagOverrides: [String: Bool] = [:]
    private var configOverrides: [String: Any] = [:]
    private var experimentOverrides: [String: ExperimentOverride] = [:]

    // Per-process spam guard for see() error reports so a hot loop can't flood
    // /collect (dedup window + hard cap; see SeeLimiter).
    private let seeLimiter = SeeLimiter()
    // Test seam: when set, built see() events are handed here (after limiter +
    // sanitize) instead of being POSTed. Set via `setSeeSink(_:)`.
    private var seeSink: (@Sendable ([String: Any]) -> Void)?

    /// Storage key for the sticky state (kept next to the anon id in the store).
    private static let stickyStoreKey = "__se_sticky"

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
        // `default` is the edge's alias for the project's default profile — the
        // same default sdk-ruby's `config.profile` carries.
        self.i18n = I18nStore(
            clientKey: clientKey,
            defaultProfile: (profile?.isEmpty == false ? profile : nil) ?? "default",
            cdnBaseURL: cdnBaseURL,
            ttl: max(0, i18nCacheTTL),
            networkEnabled: netOn,
            transport: resolvedTransport
        )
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
        // Restore any persisted sticky state so a cold start keeps enrolled units
        // pinned.
        if let raw = store.get(ShipeasyClient.stickyStoreKey),
           let data = raw.data(using: .utf8),
           let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            self.sticky = decoded
        }
        // Per-evaluation usage telemetry, tagged `client` so usage is metered on
        // the client path. Env-derived default (see above): on in prod, off
        // elsewhere; forced off when the network master switch is off.
        self.telemetry = Telemetry(
            endpoint: telemetryURL, sdkKey: clientKey, side: "client",
            env: env, disabled: !trackingOn, session: session
        )
        // Wire the internal self-monitoring channel (SDK-own-bug reporting to
        // Shipeasy's own project), tagged `client`. Inert until the ingest key is
        // baked; gated on the network switch so an offline / hermetic client
        // stays fully silent.
        InternalReport.shared.setContext(
            side: "client", sdkVersion: SDK_VERSION, enabled: netOn
        )
        // Register as the default client backing the package-level see() funcs
        // (last constructed wins — the client-SDK analog of TS's shipeasy({key})).
        setDefaultClient(self)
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

    // MARK: - Reads (served from the cached evaluate response)

    /// The bound gate value, or `default` when the client hasn't evaluated yet
    /// or the gate is absent.
    public func getFlag(_ name: String, default defaultValue: Bool = false) -> Bool {
        // A programmatic override wins and skips telemetry (an explicit decision).
        if let ov = flagOverrides[name] { return ov }
        telemetry.emit("gate", name)
        guard ready else { return defaultValue }
        return flags[name] ?? defaultValue
    }

    /// The bound dynamic config value, or `default` when absent.
    public func getConfig(_ name: String, default defaultValue: Any? = nil) -> Any? {
        // A programmatic override wins (a stored NSNull means "forced absent").
        if let ov = configOverrides[name] { return ov is NSNull ? defaultValue : ov }
        telemetry.emit("config", name)
        guard ready, let v = configs[name] else { return defaultValue }
        return v is NSNull ? nil : v
    }

    /// Assign the device user within a universe: `universe("checkout").assign()`.
    /// A universe is a mutual-exclusion pool, so the unit lands in **≤1**
    /// experiment; the returned ``Assignment`` exposes `.group` /
    /// `.get(field, fallback)` and auto-logs one exposure when enrolled (unless
    /// `assign(logExposure: false)` or telemetry is disabled). A not-enrolled unit
    /// still resolves `get()` to the universe defaults. This is the sole
    /// experiment read path — there is no `getExperiment` (ask a universe, not an
    /// experiment).
    public func universe(_ name: String) -> UniverseHandle {
        UniverseHandle(client: self, name: name)
    }

    /// Reusable handle bound to one universe; call `assign()` to pick the unit's
    /// ≤1 experiment there. Returned by ``ShipeasyClient/universe(_:)``.
    public struct UniverseHandle: Sendable {
        let client: ShipeasyClient
        let name: String

        /// Assign the bound device user within this universe. Auto-logs one
        /// exposure when enrolled (pass `logExposure: false` to suppress). Reads
        /// are `async` because the client is an `actor`.
        public func assign(logExposure: Bool = true) async -> Assignment {
            await client.assignUniverse(name, logExposure: logExposure)
        }
    }

    /// Scan the cached experiments for the ≤1 the unit is enrolled into within
    /// `name`; auto-log a single exposure when enrolled. A not-enrolled unit
    /// resolves to the universe defaults.
    func assignUniverse(_ name: String, logExposure: Bool) -> Assignment {
        telemetry.emit("experiment", name)
        let defaults = universes[name] ?? [:]
        // A programmatic override wins: if an overridden experiment maps to this
        // universe, force its variant with `params` layered over the universe
        // defaults, and skip exposure logging. The experiment must be known (present
        // in the cached assignments) so its owning universe is resolvable — matching
        // the other SDKs' override precedence.
        for (expName, ov) in experimentOverrides where experiments[expName]?.universe == name {
            return Assignment(
                name: expName,
                group: ov.group,
                params: defaults.merging(ov.params) { _, forced in forced }
            )
        }
        guard ready else { return Assignment(name: nil, group: nil, params: defaults) }
        for (expName, entry) in experiments where entry.universe == name && entry.inExperiment {
            if logExposure { emitExposure(experiment: expName, group: entry.group) }
            // Params are already merged (universe defaults ⊕ variant) by the edge.
            return Assignment(name: expName, group: entry.group, params: entry.params ?? defaults)
        }
        return Assignment(name: nil, group: nil, params: defaults)
    }

    /// Whether kill switch `name` (optionally a named per-key override) is
    /// engaged. `false` when the client isn't ready or the switch is absent.
    public func getKillswitch(_ name: String, switchKey: String? = nil) -> Bool {
        guard ready, let entry = killswitches[name] else { return false }
        if let switchKey, let map = entry as? [String: Any], let raw = map[switchKey] {
            return Eval.enabled(raw)
        }
        if let map = entry as? [String: Any] {
            return Eval.enabled(map["value"] ?? map["enabled"])
        }
        return Eval.enabled(entry)
    }

    // MARK: - i18n

    /// Fetch the published strings for `profile` (default: the configured
    /// `profile`) with the client key, so ``t(_:fallback:_:profile:)`` can resolve them.
    /// A copy younger than `i18nCacheTTL` is reused unless `force`. Returns
    /// whether strings are available; a failed fetch keeps the last good copy,
    /// logs at warn, and never throws. `configureClient(profile:)` already
    /// starts this at launch — await it before the first render to avoid a
    /// frame of raw keys.
    @discardableResult
    nonisolated public func loadStrings(profile: String? = nil, force: Bool = false) async -> Bool {
        await i18n.load(profile ?? i18n.defaultProfile, force: force)
    }

    /// Translate `key` from the cached strings of `profile` (default: the
    /// configured one). Synchronous — never touches the network on the calling
    /// thread, so it is safe in a SwiftUI `body`.
    ///
    /// - Returns `fallback` (rendered with the same variables and plural rules)
    ///   while the strings are not loaded or the key is missing — or the key
    ///   itself when no fallback is given — and starts a background fetch when
    ///   the cache is empty or older than the TTL. Mirrors sdk-ts
    ///   `i18n.t(key, fallback, vars)`; `fallback` comes before the variables so
    ///   existing `t("k", ["count": 2])` calls are unchanged.
    /// - `{{name}}` placeholders are filled from `variables`.
    /// - A numeric `count` picks a plural form: `key.<one|few|many|…>` by the
    ///   locale's CLDR rule, then `key.other`, then `key`.
    /// - ICU blocks in a value — `{count, plural, =0 {none} one {# item} other {# items}}`
    ///   — are expanded (`#` is the number; `=N` beats the category).
    nonisolated public func t(
        _ key: String, fallback: String? = nil, _ variables: [String: Any] = [:], profile: String? = nil
    ) -> String {
        let p = profile ?? i18n.defaultProfile
        i18n.refreshIfNeeded(p)
        return I18n.translate(key, fallback: fallback, variables, blob: i18n.blob(p), profile: p)
    }

    /// The BCP 47 locale `profile` serves: the fetched blob's `locale`, else the
    /// profile's language (`ru` for `ru:prod`), else `en`.
    nonisolated public func locale(profile: String? = nil) -> String {
        let p = profile ?? i18n.defaultProfile
        return I18n.locale(blob: i18n.blob(p), profile: p)
    }

    /// Date / time / number / currency / list / relative formatters bound to
    /// ``locale(profile:)``: `client.format().date(d)`, `.currency(10, code: "EUR")`.
    nonisolated public func format(profile: String? = nil) -> I18nFormat {
        I18nFormat(locale: locale(profile: profile))
    }

    // MARK: - Local overrides
    //
    // Force a flag / config / experiment to a value on the spot, winning over the
    // cached `/sdk/evaluate` assignments. Primarily for tests and the native
    // devtools overlay (which drives them live over the RN bridge). Reads are
    // `async` because the client is an `actor`, so the setters are too.

    /// Force ``getFlag(_:default:)`` to return `value`, ignoring the cached
    /// assignment. Persists until ``clearOverrides()`` (or ``removeOverride(kind:name:)``).
    public func overrideFlag(_ name: String, _ value: Bool) {
        flagOverrides[name] = value
    }

    /// Force ``getConfig(_:default:)`` to return `value`. Passing `nil` forces the
    /// config to read as absent (the caller's default), distinct from having no
    /// override at all.
    public func overrideConfig(_ name: String, _ value: Any?) {
        configOverrides[name] = value ?? NSNull()
    }

    /// Force ``universe(_:)``'s `assign()` to enrol the unit in `group` for the
    /// experiment `name`, with `params` layered over the universe defaults. No
    /// exposure is logged. The experiment must be known to the client (present in
    /// the cached assignments) so its owning universe is resolvable.
    public func overrideExperiment(_ name: String, group: String, params: [String: Any] = [:]) {
        experimentOverrides[name] = ExperimentOverride(group: group, params: params)
    }

    /// Remove a single override. `kind` is `"flag"`, `"config"`, or `"experiment"`.
    public func removeOverride(kind: String, name: String) {
        switch kind {
        case "flag": flagOverrides[name] = nil
        case "config": configOverrides[name] = nil
        default: experimentOverrides[name] = nil
        }
    }

    /// Drop every programmatic override set via the `override*` methods.
    public func clearOverrides() {
        flagOverrides.removeAll()
        configOverrides.removeAll()
        experimentOverrides.removeAll()
    }

    /// A snapshot of the current override store, shaped for the devtools overlay:
    /// `flags` (name → Bool), `configs` (name → value), `experiments` (name →
    /// forced group). A forced-absent config surfaces as `NSNull`.
    public func overridesSnapshot() -> [String: Any] {
        var experimentGroups: [String: String] = [:]
        for (name, ov) in experimentOverrides { experimentGroups[name] = ov.group }
        return [
            "flags": flagOverrides,
            "configs": configOverrides,
            "experiments": experimentGroups,
        ]
    }

    // MARK: - Events

    /// Record a conversion event for the bound user. Private attributes are
    /// stripped from `properties` before egress. Fire-and-forget.
    public func track(_ event: String, properties: [String: Any] = [:]) {
        var ev: [String: Any] = [
            "type": "metric",
            "event_name": event,
            "user_id": userId as Any,
            "anonymous_id": anonymousId,
            "ts": Int(Date().timeIntervalSince1970 * 1000),
        ]
        if userId == nil { ev.removeValue(forKey: "user_id") }
        let safeProps = stripPrivate(properties)
        if !safeProps.isEmpty { ev["properties"] = safeProps }
        send(event: ev)
    }

    /// Emit one exposure for the enrolled unit at the decision point. Called by
    /// ``assignUniverse(_:logExposure:)`` when the unit is enrolled. Fire-and-
    /// forget; never blocks.
    private func emitExposure(experiment: String, group: String) {
        var ev: [String: Any] = [
            "type": "exposure",
            "experiment": experiment,
            "group": group,
            "anonymous_id": anonymousId,
            "ts": Int(Date().timeIntervalSince1970 * 1000),
        ]
        if let userId { ev["user_id"] = userId }
        send(event: ev)
    }

    // MARK: - Internals

    /// The identity map sent to `/sdk/evaluate`: bound attributes plus the
    /// persisted anon id (and the resolved user id when signed in).
    private func evaluateUser() -> [String: Any] {
        var u = userAttributes
        u["anonymous_id"] = anonymousId
        if let userId { u["user_id"] = userId }
        return u
    }

    private func stripPrivate(_ props: [String: Any]) -> [String: Any] {
        guard !privateAttributes.isEmpty else { return props }
        return props.filter { !privateAttributes.contains($0.key) }
    }

    // MARK: - see() structured error reporting

    /// Install a test sink that receives the built see() event instead of the
    /// network POST. Test-only; pass nil to restore the network path.
    func setSeeSink(_ sink: (@Sendable ([String: Any]) -> Void)?) {
        seeSink = sink
    }

    /// Build the wire event and fire-and-forget POST it to `/collect`. Spam-
    /// guarded. Never throws into caller code. Invoked from `SeeChain.to(_:)` via
    /// `Task { await client._dispatchSee(built) }`.
    func _dispatchSee(_ built: SeeBuilt) {
        let ev = buildSeeEvent(
            built.problem,
            subject: built.subject,
            outcome: built.outcome,
            extras: built.extras.map(stripPrivate),
            side: "client",
            sdkVersion: SDK_VERSION,
            env: env,
            correlationId: built.correlationId
        )
        if !seeLimiter.shouldSend(ev) { return }
        if let seeSink {
            seeSink(ev)
            return
        }
        send(event: ev)
    }

    /// POST `/sdk/evaluate` for the bound user and apply the returned
    /// assignments. Never throws into caller code — a failed refresh leaves the
    /// last-known assignments in place (or the safe defaults before first fetch).
    private func refresh() async {
        // Fully offline (env-derived default outside prod, or explicit opt-out):
        // never hit /sdk/evaluate. Reads serve the safe defaults.
        guard networkEnabled else { return }
        var body: [String: Any] = ["user": evaluateUser()]
        if !privateAttributes.isEmpty { body["private_attributes"] = privateAttributes }
        if !sticky.isEmpty { body["sticky"] = sticky }
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }

        var comps = URLComponents(url: baseURL.appendingPathComponent("/sdk/evaluate"), resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "env", value: env)]
        guard let url = comps?.url else { return }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = data
        req.setValue(clientKey, forHTTPHeaderField: "X-SDK-Key")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            let (respData, http) = try await transport(req)
            guard http.statusCode == 200,
                  let root = try? JSONSerialization.jsonObject(with: respData) as? [String: Any]
            else {
                Log.warn("shipeasy: /sdk/evaluate returned an unexpected response")
                return
            }
            apply(root)
            ready = true
        } catch {
            Log.warn("shipeasy: /sdk/evaluate failed: \(error)")
        }
    }

    /// Decode the flat assignment response into the read caches.
    private func apply(_ root: [String: Any]) {
        if let f = root["flags"] as? [String: Any] {
            var out: [String: Bool] = [:]
            for (k, v) in f { out[k] = (v as? Bool) ?? Eval.enabled(v) }
            flags = out
        }
        if let c = root["configs"] as? [String: Any] { configs = c }
        if let k = root["killswitches"] as? [String: Any] { killswitches = k }
        if let e = root["experiments"] as? [String: Any] {
            var out: [String: CachedExperiment] = [:]
            for (name, raw) in e {
                guard let m = raw as? [String: Any] else { continue }
                let params = m["params"]
                out[name] = CachedExperiment(
                    inExperiment: (m["inExperiment"] as? Bool) ?? false,
                    group: (m["group"] as? String) ?? "control",
                    params: (params is NSNull ? nil : params) as? [String: Any],
                    universe: m["universe"] as? String
                )
            }
            experiments = out
        }
        // Top-level `universes: { name: { defaults: {...} } }` so a not-enrolled
        // unit still resolves `universe(name).assign().get(field)` to the default.
        if let u = root["universes"] as? [String: Any] {
            var out: [String: [String: Any]] = [:]
            for (name, raw) in u {
                let defaults = (raw as? [String: Any])?["defaults"] as? [String: Any]
                out[name] = defaults ?? [:]
            }
            universes = out
        }
        if let s = root["sticky"] as? [String: Any] {
            sticky = s
            // Persist so a cold start keeps enrolled units pinned.
            if let data = try? JSONSerialization.data(withJSONObject: s),
               let str = String(data: data, encoding: .utf8) {
                store.set(ShipeasyClient.stickyStoreKey, str)
            }
        }
    }

    /// Fire-and-forget one event to `/collect` with the client key. No-op when
    /// the network master switch is off (track / exposure / identify / see all
    /// route through here, so this one gate keeps the client fully offline).
    private func send(event: [String: Any]) {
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
/// ``configureClient(clientKey:baseURL:env:session:isNetworkEnabled:isTrackingEnabled:telemetryURL:store:privateAttributes:transport:profile:cdnBaseURL:i18nCacheTTL:)``.
/// First-config-wins, matching the server SDK's `configure(...)` idempotency.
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

/// Configure the package-global native client and kick off an initial anonymous
/// evaluation so flags resolve before an explicit ``ShipeasyClient/identify(_:)``.
///
/// First-config-wins: the first call builds the client; later calls return the
/// already-built one. Call this once at app launch with your **public client
/// key** (never a server key — a server key must never ship in an app binary).
/// The device `anonymous_id` is resolved from `store` (``UserDefaults`` by
/// default) and persisted, so a logged-out user buckets identically across
/// launches.
///
/// i18n rides the same call — there is no separate i18n init: `profile`
/// (`"ru:prod"`; default: the project's default profile) is what
/// ``ShipeasyClient/t(_:fallback:_:profile:)`` translates from, fetched from `cdnBaseURL`
/// and cached for `i18nCacheTTL` seconds.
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
            profile: profile,
            cdnBaseURL: cdnBaseURL,
            i18nCacheTTL: i18nCacheTTL
        )
    }
    if fresh {
        // Fire-and-forget an anonymous evaluation so `getFlag(...)` resolves for
        // logged-out users without an explicit identify().
        Task { await client.identify([:]) }
        // An app that names its i18n profile gets its strings fetched at launch
        // too. Without one, nothing is fetched until the first `t()` — a
        // flags-only app pays no i18n request.
        if profile != nil { Task { await client.loadStrings() } }
    }
    return client
}

/// The client built by ``configureClient(clientKey:...)``, or `nil` if not yet
/// configured.
public func shipeasyClient() -> ShipeasyClient? {
    ClientGlobal.shared.current()
}

/// Drop the package-global client. Tests only.
public func resetClientConfig() {
    ClientGlobal.shared.reset()
}
