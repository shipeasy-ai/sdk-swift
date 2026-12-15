import Foundation
import ShipeasyCore
import ShipeasyRelease

// MARK: - Experiments module: universes, assign(), exposures, sticky bucketing
//
//     import ShipeasyCore
//     import ShipeasyExperiments
//
//     configureClient(clientKey: "pk_live_…", modules: [ExperimentsModule()])
//     let a = await shipeasyClient()!.universe("checkout").assign()
//
// Reads serve the shared `/sdk/evaluate` result (ShipeasyRelease) — the same
// fetch `FlagsModule` uses, so listing both costs one request. This module
// does not answer `getFlag`; that still needs `FlagsModule()`.

/// The experiments module: `universe(_:).assign()`, exposure logging, sticky
/// bucketing and the `overrideExperiment` test helper. Pass it to
/// `configureClient(clientKey:modules:)`.
public struct ExperimentsModule: ShipeasyModule, ShipeasyModuleFactory {
    public let name = "experiments"
    public init() {}

    package var requires: [any ShipeasyModule] { [ReleaseModule()] }

    package func makeState(
        _ context: ModuleContext,
        dependencies: [String: any ShipeasyModuleState]
    ) -> any ShipeasyModuleState {
        // `requires` guarantees the release state was registered first.
        ExperimentsState(release: dependencies[ReleaseModule.moduleName] as! ReleaseState)
    }
}

/// One client's experiment overrides over the shared release state. Mutated
/// only on the client's actor.
final class ExperimentsState: ShipeasyModuleState {
    let release: ReleaseState
    var overrides: [String: ExperimentOverride] = [:]

    init(release: ReleaseState) { self.release = release }

    func clearOverrides() { overrides.removeAll() }

    func removeOverride(kind: String, name: String) {
        // `kind` other than flag/config means experiment (the pre-modular contract).
        if kind != "flag" && kind != "config" { overrides[name] = nil }
    }

    func snapshotOverrides(into snapshot: inout [String: Any]) {
        var groups: [String: String] = [:]
        for (name, ov) in overrides { groups[name] = ov.group }
        snapshot["experiments"] = groups
    }
}

extension ShipeasyClient {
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
        /// are `async` because the client is an `actor`. Without
        /// ``ExperimentsModule`` configured: one warning, then a not-enrolled
        /// assignment (`get` returns your fallback).
        public func assign(logExposure: Bool = true) async -> Assignment {
            await client.assignUniverse(name, logExposure: logExposure)
        }
    }

    /// Scan the cached experiments for the ≤1 the unit is enrolled into within
    /// `name`; auto-log a single exposure when enrolled. A not-enrolled unit
    /// resolves to the universe defaults.
    func assignUniverse(_ name: String, logExposure: Bool) -> Assignment {
        guard let state = modules.state("experiments", as: ExperimentsState.self) else {
            MissingModule.warn("experiments", api: "universe().assign", add: "ExperimentsModule()", from: "ShipeasyExperiments")
            return Assignment(name: nil, group: nil, params: [:])
        }
        let release = state.release
        telemetry.emit("experiment", name)
        let defaults = release.universes[name] ?? [:]
        // A programmatic override wins: if an overridden experiment maps to this
        // universe, force its variant with `params` layered over the universe
        // defaults, and skip exposure logging. The experiment must be known (present
        // in the cached assignments) so its owning universe is resolvable — matching
        // the other SDKs' override precedence.
        for (expName, ov) in state.overrides where release.experiments[expName]?.universe == name {
            return Assignment(
                name: expName,
                group: ov.group,
                params: defaults.merging(ov.params) { _, forced in forced }
            )
        }
        guard release.ready else { return Assignment(name: nil, group: nil, params: defaults) }
        for (expName, entry) in release.experiments where entry.universe == name && entry.inExperiment {
            if logExposure { emitExposure(experiment: expName, group: entry.group) }
            // Params are already merged (universe defaults ⊕ variant) by the edge.
            return Assignment(name: expName, group: entry.group, params: entry.params ?? defaults)
        }
        return Assignment(name: nil, group: nil, params: defaults)
    }

    /// Force ``universe(_:)``'s `assign()` to enrol the unit in `group` for the
    /// experiment `name`, with `params` layered over the universe defaults. No
    /// exposure is logged. The experiment must be known to the client (present in
    /// the cached assignments) so its owning universe is resolvable. Fails loudly
    /// (error log + debug assertion) when ``ExperimentsModule`` is not
    /// configured — an ignored override hides a broken test.
    public func overrideExperiment(_ name: String, group: String, params: [String: Any] = [:]) {
        guard let state = modules.state("experiments", as: ExperimentsState.self) else {
            return MissingModule.fail("experiments", api: "overrideExperiment", add: "ExperimentsModule()", from: "ShipeasyExperiments")
        }
        state.overrides[name] = ExperimentOverride(group: group, params: params)
    }

    /// Emit one exposure for the enrolled unit at the decision point. Fire-and-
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
}
