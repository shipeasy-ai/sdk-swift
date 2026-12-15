import Foundation
import ShipeasyCore

// URLRequest lives in FoundationNetworking on non-Apple platforms (Linux).
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Shared release state (internal)
//
// The one `POST /sdk/evaluate` result the flags and experiments modules read:
// flags, configs, kill switches, experiment assignments, universe defaults and
// sticky bucketing — one round-trip for both. Never a product of its own:
// `FlagsModule` and `ExperimentsModule` register it through `requires`, and
// without either nothing calls `/sdk/evaluate`.
//
// The client evaluates nothing locally (the edge owns evaluation); this state
// only caches the projection and echoes the opaque sticky state back.

/// Registers the shared `/sdk/evaluate` state. Internal: apps list
/// `FlagsModule()` / `ExperimentsModule()`, which require it.
package struct ReleaseModule: ShipeasyModule, ShipeasyModuleFactory {
    package static let moduleName = "release"
    package let name = ReleaseModule.moduleName
    package init() {}

    package func makeState(
        _ context: ModuleContext,
        dependencies: [String: any ShipeasyModuleState]
    ) -> any ShipeasyModuleState {
        ReleaseState(context)
    }
}

/// One experiment entry from the cached `/sdk/evaluate` response, retaining the
/// owning `universe` so `universe(_:)` can scan the pool.
package struct CachedExperiment: Sendable {
    package let inExperiment: Bool
    package let group: String
    package let params: [String: Any]?
    package let universe: String?
}

/// The cached `/sdk/evaluate` projection for one client. Mutated only on the
/// client's actor (identify hook + module reads).
package final class ReleaseState: ShipeasyModuleState {
    /// Storage key for the sticky state (kept next to the anon id in the store).
    static let stickyStoreKey = "__se_sticky"

    private let context: ModuleContext

    package private(set) var ready = false
    package private(set) var flags: [String: Bool] = [:]
    package private(set) var configs: [String: Any] = [:]
    package private(set) var killswitches: [String: Any] = [:]
    package private(set) var experiments: [String: CachedExperiment] = [:]
    /// Per-universe param defaults (`name → default map`) from the cached
    /// response, so `universe(_:)` resolves `get(field)` to the universe default
    /// even when the unit is not enrolled in any experiment there.
    package private(set) var universes: [String: [String: Any]] = [:]
    /// Opaque sticky-bucketing state echoed back to the edge on each evaluate so
    /// enrolled units stay pinned to their variant across allocation changes.
    private var sticky: [String: Any] = [:]

    init(_ context: ModuleContext) {
        self.context = context
        // Restore any persisted sticky state so a cold start keeps enrolled units
        // pinned.
        if let raw = context.store.get(ReleaseState.stickyStoreKey),
           let data = raw.data(using: .utf8),
           let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            self.sticky = decoded
        }
    }

    /// POST `/sdk/evaluate` for the bound user and apply the returned
    /// assignments. Never throws into caller code — a failed refresh leaves the
    /// last-known assignments in place (or the safe defaults before first fetch).
    package func onIdentify(_ client: isolated ShipeasyClient) async {
        guard context.networkEnabled else { return }
        var body: [String: Any] = ["user": client.evaluateUser()]
        if !context.privateAttributes.isEmpty { body["private_attributes"] = context.privateAttributes }
        if !sticky.isEmpty { body["sticky"] = sticky }
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }

        var comps = URLComponents(
            url: context.baseURL.appendingPathComponent("/sdk/evaluate"),
            resolvingAgainstBaseURL: false
        )
        comps?.queryItems = [URLQueryItem(name: "env", value: context.env)]
        guard let url = comps?.url else { return }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = data
        req.setValue(context.clientKey, forHTTPHeaderField: "X-SDK-Key")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let request = req
        do {
            let (respData, http) = try await context.transport(request)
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
    func apply(_ root: [String: Any]) {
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
                context.store.set(ReleaseState.stickyStoreKey, str)
            }
        }
    }
}

// The client evaluates nothing locally (the edge owns evaluation over
// `/sdk/evaluate`); it only needs to coerce the loosely-typed values the edge
// returns for flags and kill switches into a `Bool`.
package enum Eval {
    /// Coerce an edge-returned value (`Bool`, or `1`/`1.0`) into a Bool.
    package static func enabled(_ v: Any?) -> Bool {
        if let b = v as? Bool { return b }
        if let i = v as? Int { return i == 1 }
        if let d = v as? Double { return d == 1 }
        return false
    }
}
