import Foundation

// MARK: - Module registry
//
// The SDK is a core plus feature modules, each its own SwiftPM library product
// (ShipeasyFlags, ShipeasyExperiments, ShipeasyEvents, ShipeasyErrors,
// ShipeasyI18n). A module target declares its public API as an extension on
// `ShipeasyClient` and a descriptor (`FlagsModule()`, …) the app lists in the
// one `configureClient(clientKey:modules:)` call. Core never imports a module:
// it only knows the protocols below, so linking core links no feature code.
//
// Two failure modes, by design:
//   - A module whose product is not imported: its API does not exist — a
//     compile error, not a runtime surprise.
//   - A module that is linked (e.g. via the `Shipeasy` barrel) but not listed in
//     `modules:`: its reads log ONE warning per module + API and return the
//     not-ready default. Test helpers (`overrideFlag`, …) fail loudly instead.

/// A feature module you pass to `configureClient(clientKey:modules:)`:
/// `FlagsModule()`, `ExperimentsModule()`, `EventsModule()`, `ErrorsModule()`,
/// `I18nModule(profile:)`. Import each from its own product so code for modules
/// you don't use never reaches your binary.
public protocol ShipeasyModule: Sendable {
    /// Stable module name: `"flags"`, `"experiments"`, `"events"`, `"errors"`,
    /// `"i18n"`.
    var name: String { get }
}

/// What core needs from a module descriptor. Package-internal so the hooks are
/// not public API.
package protocol ShipeasyModuleFactory: ShipeasyModule {
    /// Modules registered (once) before this one.
    var requires: [any ShipeasyModule] { get }
    /// Build this module's per-client state. `dependencies` holds the state of
    /// every module registered so far (including `requires`), by name.
    func makeState(
        _ context: ModuleContext,
        dependencies: [String: any ShipeasyModuleState]
    ) -> any ShipeasyModuleState
}

extension ShipeasyModuleFactory {
    package var requires: [any ShipeasyModule] { [] }
}

/// One module's per-client state plus the lifecycle hooks core calls. Every
/// hook has a no-op default.
package protocol ShipeasyModuleState: AnyObject {
    /// Runs on `identify` / `reset` / `refreshAssignments` (network enabled
    /// only), in registration order, on the client's actor.
    func onIdentify(_ client: isolated ShipeasyClient) async
    /// Runs once when `configureClient(...)` builds the client.
    func onConfigured(_ client: ShipeasyClient)
    /// `clearOverrides()` fan-out.
    func clearOverrides()
    /// `removeOverride(kind:name:)` fan-out.
    func removeOverride(kind: String, name: String)
    /// `overridesSnapshot()` fan-out: write this module's keys.
    func snapshotOverrides(into snapshot: inout [String: Any])
}

extension ShipeasyModuleState {
    package func onIdentify(_ client: isolated ShipeasyClient) async {}
    package func onConfigured(_ client: ShipeasyClient) {}
    package func clearOverrides() {}
    package func removeOverride(kind: String, name: String) {}
    package func snapshotOverrides(into snapshot: inout [String: Any]) {}
}

/// The core settings a module's state is built from.
package struct ModuleContext: Sendable {
    package let clientKey: String
    package let baseURL: URL
    package let env: String
    package let store: AnonymousStore
    package let transport: ShipeasyClient.Transport
    package let networkEnabled: Bool
    package let privateAttributes: [String]
}

/// The configured modules of one client, in registration order (dependencies
/// first). Immutable after init, so lookups are safe from any isolation.
package final class ModuleRegistry: @unchecked Sendable {
    package let ordered: [(name: String, state: any ShipeasyModuleState)]
    private let byName: [String: any ShipeasyModuleState]

    init(_ modules: [any ShipeasyModule], context: ModuleContext) {
        var ordered: [(name: String, state: any ShipeasyModuleState)] = []
        var byName: [String: any ShipeasyModuleState] = [:]
        func register(_ module: any ShipeasyModule) {
            guard let factory = module as? any ShipeasyModuleFactory else {
                Log.warn("shipeasy: ignoring unknown module \"\(module.name)\" — pass FlagsModule(), ExperimentsModule(), EventsModule(), ErrorsModule() or I18nModule()")
                return
            }
            if byName[factory.name] != nil { return }
            for dep in factory.requires { register(dep) }
            let state = factory.makeState(context, dependencies: byName)
            byName[factory.name] = state
            ordered.append((factory.name, state))
        }
        for module in modules { register(module) }
        self.ordered = ordered
        self.byName = byName
    }

    /// The configured state of module `name`, or nil when it isn't configured.
    package func state<S>(_ name: String, as _: S.Type = S.self) -> S? {
        byName[name] as? S
    }

    package func has(_ name: String) -> Bool { byName[name] != nil }

    package var names: [String] { ordered.map(\.name) }
}

// MARK: - Missing-module diagnostics

/// How a module's API reports that the module isn't configured.
package enum MissingModule {
    private static let lock = NSLock()
    private static var warned = Set<String>()
    private static var failHandler: (@Sendable (String) -> Void)?

    private static func message(_ module: String, _ api: String, _ descriptor: String, _ product: String) -> String {
        "\(api)() needs the \(module) module — add \(descriptor) (import \(product)) to configureClient(modules: [...])."
    }

    /// Log ONE warning per module + API, then the caller returns its
    /// not-ready default. A missing module never throws or traps on a read.
    package static func warn(_ module: String, api: String, add descriptor: String, from product: String) {
        let key = "\(module):\(api)"
        let first: Bool = {
            lock.lock(); defer { lock.unlock() }
            return warned.insert(key).inserted
        }()
        guard first else { return }
        Log.warn("shipeasy: \(message(module, api, descriptor, product)) Returning the default.")
    }

    /// Test helpers (`overrideFlag`, …) fail loudly: an override that silently
    /// does nothing hides a broken test. Logs at error and trips an
    /// `assertionFailure` (debug builds and tests); release builds log only.
    package static func fail(_ module: String, api: String, add descriptor: String, from product: String) {
        let msg = "shipeasy: \(message(module, api, descriptor, product)) The call was ignored."
        let handler: (@Sendable (String) -> Void)? = {
            lock.lock(); defer { lock.unlock() }
            return failHandler
        }()
        Log.error(msg)
        if let handler {
            handler(msg)
        } else {
            assertionFailure(msg)
        }
    }

    /// Test seam: forget which warnings were logged.
    package static func resetWarningsForTests() {
        lock.lock(); defer { lock.unlock() }
        warned.removeAll()
    }

    /// Test seam: receive `fail(...)` messages instead of the assertion.
    package static func setFailHandlerForTests(_ handler: (@Sendable (String) -> Void)?) {
        lock.lock(); defer { lock.unlock() }
        failHandler = handler
    }
}
