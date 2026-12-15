import Foundation
import ShipeasyCore
import ShipeasyRelease

// MARK: - Flags module: feature flags, kill switches, dynamic configs
//
//     import ShipeasyCore
//     import ShipeasyFlags
//
//     configureClient(clientKey: "pk_live_…", modules: [FlagsModule()])
//     let on = await shipeasyClient()?.getFlag("new_checkout") ?? false
//
// Reads serve the shared `/sdk/evaluate` result (ShipeasyRelease), fetched on
// `identify` / `reset` / `refreshAssignments`. Listing `ExperimentsModule()` as
// well shares that one fetch.

/// The flags module: `getFlag`, `getConfig`, `getKillswitch`, and the
/// `overrideFlag` / `overrideConfig` test helpers. Pass it to
/// `configureClient(clientKey:modules:)`.
public struct FlagsModule: ShipeasyModule, ShipeasyModuleFactory {
    public let name = "flags"
    public init() {}

    package var requires: [any ShipeasyModule] { [ReleaseModule()] }

    package func makeState(
        _ context: ModuleContext,
        dependencies: [String: any ShipeasyModuleState]
    ) -> any ShipeasyModuleState {
        // `requires` guarantees the release state was registered first.
        FlagsState(release: dependencies[ReleaseModule.moduleName] as! ReleaseState)
    }

    static func warnMissing(_ api: String) {
        MissingModule.warn("flags", api: api, add: "FlagsModule()", from: "ShipeasyFlags")
    }

    static func failMissing(_ api: String) {
        MissingModule.fail("flags", api: api, add: "FlagsModule()", from: "ShipeasyFlags")
    }
}

/// One client's flag / config / kill-switch reads plus their programmatic
/// overrides. Mutated only on the client's actor.
final class FlagsState: ShipeasyModuleState {
    let release: ReleaseState
    // Programmatic overrides (Statsig-style): force a flag / config to a value
    // on the spot. They WIN over the cached `/sdk/evaluate` assignments and skip
    // telemetry — an explicit in-code (or devtools) decision. The native
    // devtools overlay drives these live over the RN bridge.
    var flagOverrides: [String: Bool] = [:]
    var configOverrides: [String: Any] = [:]

    init(release: ReleaseState) { self.release = release }

    func clearOverrides() {
        flagOverrides.removeAll()
        configOverrides.removeAll()
    }

    func removeOverride(kind: String, name: String) {
        switch kind {
        case "flag": flagOverrides[name] = nil
        case "config": configOverrides[name] = nil
        default: break
        }
    }

    func snapshotOverrides(into snapshot: inout [String: Any]) {
        snapshot["flags"] = flagOverrides
        snapshot["configs"] = configOverrides
    }
}

extension ShipeasyClient {
    var flagsState: FlagsState? { modules.state("flags", as: FlagsState.self) }

    // MARK: Reads (served from the cached evaluate response)

    /// The bound gate value, or `default` when the client hasn't evaluated yet,
    /// the gate is absent, or ``FlagsModule`` is not configured (one warning).
    public func getFlag(_ name: String, default defaultValue: Bool = false) -> Bool {
        guard let state = flagsState else {
            FlagsModule.warnMissing("getFlag")
            return defaultValue
        }
        // A programmatic override wins and skips telemetry (an explicit decision).
        if let ov = state.flagOverrides[name] { return ov }
        telemetry.emit("gate", name)
        guard state.release.ready else { return defaultValue }
        return state.release.flags[name] ?? defaultValue
    }

    /// The bound dynamic config value, or `default` when absent (or when
    /// ``FlagsModule`` is not configured — one warning).
    public func getConfig(_ name: String, default defaultValue: Any? = nil) -> Any? {
        guard let state = flagsState else {
            FlagsModule.warnMissing("getConfig")
            return defaultValue
        }
        // A programmatic override wins (a stored NSNull means "forced absent").
        if let ov = state.configOverrides[name] { return ov is NSNull ? defaultValue : ov }
        telemetry.emit("config", name)
        guard state.release.ready, let v = state.release.configs[name] else { return defaultValue }
        return v is NSNull ? nil : v
    }

    /// Whether kill switch `name` (optionally a named per-key override) is
    /// engaged. `false` when the client isn't ready, the switch is absent, or
    /// ``FlagsModule`` is not configured (one warning).
    public func getKillswitch(_ name: String, switchKey: String? = nil) -> Bool {
        guard let state = flagsState else {
            FlagsModule.warnMissing("getKillswitch")
            return false
        }
        guard state.release.ready, let entry = state.release.killswitches[name] else { return false }
        if let switchKey, let map = entry as? [String: Any], let raw = map[switchKey] {
            return Eval.enabled(raw)
        }
        if let map = entry as? [String: Any] {
            return Eval.enabled(map["value"] ?? map["enabled"])
        }
        return Eval.enabled(entry)
    }

    // MARK: Local overrides (tests + devtools)

    /// Force ``getFlag(_:default:)`` to return `value`, ignoring the cached
    /// assignment. Persists until `clearOverrides()` (or
    /// `removeOverride(kind:name:)`). Fails loudly (error log + debug assertion)
    /// when ``FlagsModule`` is not configured — an ignored override hides a
    /// broken test.
    public func overrideFlag(_ name: String, _ value: Bool) {
        guard let state = flagsState else { return FlagsModule.failMissing("overrideFlag") }
        state.flagOverrides[name] = value
    }

    /// Force ``getConfig(_:default:)`` to return `value`. Passing `nil` forces the
    /// config to read as absent (the caller's default), distinct from having no
    /// override at all. Fails loudly when ``FlagsModule`` is not configured.
    public func overrideConfig(_ name: String, _ value: Any?) {
        guard let state = flagsState else { return FlagsModule.failMissing("overrideConfig") }
        state.configOverrides[name] = value ?? NSNull()
    }
}
