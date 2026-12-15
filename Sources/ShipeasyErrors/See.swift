import Foundation
import ShipeasyCore

// URLRequest lives in FoundationNetworking on non-Apple platforms (Linux).
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - see() structured error reporting (the errors module)
//
// Add `ErrorsModule()` to `configureClient(clientKey:modules:)`. Without it the
// chain is a no-op: `see(...)` logs one warning and nothing is sent. The wire
// event, sanitizer and spam limiter live in core (SeeEvent.swift) because the
// SDK's internal error reporting builds the same event.
//
// Mirrors `@shipeasy/sdk` (`packages/ts-sdk/src/see/core.ts`) and the Python
// reference (`sdk-python/shipeasy/_see.py`). Every handled exception documents
// its product *consequence*, not just its stack:
//
//     do {
//         try chargeCard(order)
//     } catch {
//         client.see(error).causesThe("checkout").to("use the backup processor")
//     }
//
// Dispatch model (differs from the TS microtask): `to(_:)` is the terminal — it
// builds the wire event and fire-and-forgets the POST to `/collect`.
// `causesThe(_:)` and `extras(_:)` are chainable setters that may be called in
// any order *before* `to(_:)`; `to(_:)` also accepts the extras inline as
// `.to("outcome", extras: [...])`, so there is no ordering to remember.
// `ShipeasyClient` is an `actor`, so the chain is a plain (non-isolated) `final
// class` that captures the client and accumulates state synchronously; `to(_:)`
// hops onto the actor via a detached `Task` to dispatch.

private let SEE_DEFAULT_SUBJECT = "app"
private let SEE_DEFAULT_OUTCOME = "hit an error"

// MARK: Cross-network correlation
//
// Ingest joins an app error report and a server error report that share a
// `correlation_id`, and records the server exception as the app error's cause.
// The server SDKs read that token from the `X-SE-Correlation` request header.
// The browser SDK patches `fetch`/XHR to do this automatically; the native
// client deliberately does NOT swizzle URLSession. Instead it is explicit:
//
//     let (request, correlationId) = correlate(URLRequest(url: apiURL))
//     do {
//         let (data, response) = try await URLSession.shared.data(for: request)
//         …
//     } catch {
//         see(error).correlated(with: correlationId).causesThe("feed").to("show the cached feed")
//     }

/// Request header the server SDKs read the correlation token from.
let SEE_CORRELATION_HEADER = "X-SE-Correlation"

/// Correlate a request your app makes to its own backend.
///
/// Returns a copy of `request` carrying a fresh `X-SE-Correlation` UUID header,
/// plus that token. Send the returned request; if it fails, pass the token to
/// ``SeeChain/correlated(with:)`` so the app's error report links to the server
/// exception behind it. Any existing `X-SE-Correlation` value is replaced — one
/// token per request. Only correlate requests to your own backend (the one
/// running a Shipeasy server SDK), never third-party hosts.
public func correlate(_ request: URLRequest) -> (request: URLRequest, correlationId: String) {
    let token = UUID().uuidString
    var copy = request
    copy.setValue(token, forHTTPHeaderField: SEE_CORRELATION_HEADER)
    return (copy, token)
}

/// A non-exception problem. The name is a stable fingerprint key — put variable
/// data in `.extras()`, never in the name.
public struct Violation: Sendable {
    public let name: String
    public init(_ name: String) { self.name = name }
}

// MARK: Built carrier (handed to the actor dispatcher)

/// A finalized chain, ready for the actor to build + send. `@unchecked Sendable`
/// because `extras` is `[String: Any]`; the values we keep are value types.
struct SeeBuilt: @unchecked Sendable {
    let problem: SeeProblem
    let subject: String
    let outcome: String
    let extras: [String: Any]?
    var correlationId: String? = nil
}

// MARK: Fluent chains

/// Accumulates consequence + extras; `to(_:)` dispatches once. Synchronous so
/// usage reads `client.see(e).causesThe("checkout").to("use cached prices")`.
public final class SeeChain {
    private let problem: SeeProblem
    private weak var client: ShipeasyClient?
    private var subject: String?
    private var outcome: String?
    private var extras: [String: Any]?
    private var correlationId: String?
    private var done = false

    init(problem: SeeProblem, client: ShipeasyClient?) {
        self.problem = problem
        self.client = client
    }

    @discardableResult
    public func causesThe(_ subject: String) -> SeeChain {
        self.subject = subject
        return self
    }

    /// Link this report to the server exception behind it: pass the token
    /// ``correlate(_:)`` returned for the failed request. The event then carries
    /// `correlation_id`, and ingest records the matching server error as its
    /// cause. A nil or malformed token (not `^[A-Za-z0-9-]{8,64}$`) is dropped
    /// and the report is sent uncorrelated. May be called before `to(_:)`.
    @discardableResult
    public func correlated(with correlationId: String?) -> SeeChain {
        guard let correlationId else { return self }
        if isValidCorrelationId(correlationId) {
            self.correlationId = correlationId
        } else {
            Log.warn("see().correlated(with:) ignored a malformed correlation id")
        }
        return self
    }

    /// Merge extras (later wins). May be called before `to(_:)`.
    @discardableResult
    public func extras(_ dict: [String: Any]) -> SeeChain {
        if !dict.isEmpty {
            var merged = self.extras ?? [:]
            for (k, v) in dict { merged[k] = v }
            self.extras = merged
        }
        return self
    }

    /// Terminal: build the event and fire-and-forget the report. Idempotent —
    /// calling twice is a no-op. Never throws into caller code.
    ///
    /// `extras` may be passed inline here as the trailing form
    /// `.to("outcome", extras: ["order_id": oid])` — merged like a final
    /// `.extras(...)` call (folds under any earlier `.extras`, later wins), so
    /// there is no ordering to remember. The merge happens synchronously on the
    /// calling side before the actor hop, exactly like `.extras(...)`.
    public func to(_ outcome: String, extras: [String: Any]? = nil) {
        if done { return }
        // Fold inline extras in before the hop, same as a final `.extras(...)`.
        if let extras, !extras.isEmpty {
            var merged = self.extras ?? [:]
            for (k, v) in extras { merged[k] = v }
            self.extras = merged
        }
        done = true
        self.outcome = outcome
        guard let client else { return }
        let built = SeeBuilt(
            problem: problem,
            subject: subject ?? SEE_DEFAULT_SUBJECT,
            outcome: outcome.isEmpty ? SEE_DEFAULT_OUTCOME : outcome,
            extras: self.extras,
            correlationId: correlationId
        )
        Task { await client._dispatchSee(built) }
    }
}

/// `controlFlowException(e).because("because ...")` — marks the exception
/// expected and reports NOTHING. Swift errors are values, so there is no global
/// identity set to stamp; the marker is best-effort and `extras` is stored for
/// local debugging only (an expected exception is never transmitted).
public final class ControlFlowChain {
    private let err: Error
    init(_ err: Error) { self.err = err }

    @discardableResult
    public func because(_ reason: String) -> ControlFlowTail {
        ControlFlowTail(err, reason)
    }
}

public final class ControlFlowTail {
    let err: Error
    public let reason: String
    public private(set) var localExtras: [String: Any]?

    init(_ err: Error, _ reason: String) {
        self.err = err
        self.reason = reason
    }

    /// Stored for local debugging only — never sent. Returns self for chaining.
    @discardableResult
    public func extras(_ dict: [String: Any]) -> ControlFlowTail {
        localExtras = sanitizeExtras(dict)
        return self
    }
}

// MARK: The module

/// The errors module: `see()` / `seeViolation()` / `controlFlowException()`.
/// Pass it to `configureClient(clientKey:modules:)`.
public struct ErrorsModule: ShipeasyModule, ShipeasyModuleFactory {
    public let name = "errors"
    public init() {}

    package func makeState(
        _ context: ModuleContext,
        dependencies: [String: any ShipeasyModuleState]
    ) -> any ShipeasyModuleState {
        ErrorsState()
    }

    static func warnMissing(_ api: String) {
        MissingModule.warn("errors", api: api, add: "ErrorsModule()", from: "ShipeasyErrors")
    }
}

/// One client's see() state: the per-process spam guard and the test sink.
final class ErrorsState: ShipeasyModuleState {
    // Per-process spam guard for see() error reports so a hot loop can't flood
    // /collect (dedup window + hard cap; see SeeLimiter).
    let seeLimiter = SeeLimiter()
    // Test seam: when set, built see() events are handed here (after limiter +
    // sanitize) instead of being POSTed. Set via `setSeeSink(_:)`.
    var seeSink: (@Sendable ([String: Any]) -> Void)?
}

// MARK: Global default client + package-level functions

/// Register the client backing the package-level `see()` functions. Called
/// automatically when a ``ShipeasyClient`` is constructed (last wins).
public func setDefaultClient(_ client: ShipeasyClient?) {
    DefaultClientBox.shared.set(client)
}

/// Report a caught error via the default client. Use `client.see(_:)` to target
/// a specific client.
public func see(_ problem: Error) -> SeeChain {
    guard let c = DefaultClientBox.shared.get() else {
        Log.warn("see() called before a client was created — error dropped")
        return SeeChain(problem: .error(problem), client: nil)
    }
    return c.see(problem)
}

/// Report a non-exception problem via the default client.
public func seeViolation(_ name: String) -> SeeChain {
    guard let c = DefaultClientBox.shared.get() else {
        Log.warn("seeViolation() called before a client was created — error dropped")
        return SeeChain(problem: .violation(name), client: nil)
    }
    return c.seeViolation(name)
}

/// Mark an exception as expected control flow (reports nothing). Works without a
/// client — it only carries metadata for local debugging.
public func controlFlowException(_ err: Error) -> ControlFlowChain {
    ControlFlowChain(err)
}

// MARK: ShipeasyClient integration

public extension ShipeasyClient {
    /// Report a caught error. Fire-and-forget; never blocks or throws into the
    /// caller. `nonisolated` so the chain reads synchronously — terminate with
    /// `.to(outcome)`:
    ///
    ///     client.see(error).causesThe("checkout").to("use cached prices")
    ///
    /// Without ``ErrorsModule`` configured: one warning, then a no-op chain.
    nonisolated func see(_ problem: Error) -> SeeChain {
        SeeChain(problem: .error(problem), client: errorsClient("see"))
    }

    /// Report a non-exception problem. The name is a stable fingerprint key —
    /// put variable data in `.extras()`, never the name.
    nonisolated func seeViolation(_ name: String) -> SeeChain {
        SeeChain(problem: .violation(name), client: errorsClient("seeViolation"))
    }

    /// Mark an exception as expected control flow — reports nothing.
    nonisolated func controlFlowException(_ err: Error) -> ControlFlowChain {
        ControlFlowChain(err)
    }
}

extension ShipeasyClient {
    /// `self` when the errors module is configured, else nil (a no-op chain)
    /// after one warning.
    nonisolated func errorsClient(_ api: String) -> ShipeasyClient? {
        if modules.has("errors") { return self }
        ErrorsModule.warnMissing(api)
        return nil
    }

    /// Install a test sink that receives the built see() event instead of the
    /// network POST. Test-only; pass nil to restore the network path.
    func setSeeSink(_ sink: (@Sendable ([String: Any]) -> Void)?) {
        modules.state("errors", as: ErrorsState.self)?.seeSink = sink
    }

    /// Build the wire event and fire-and-forget POST it to `/collect`. Spam-
    /// guarded. Never throws into caller code. Invoked from `SeeChain.to(_:)` via
    /// `Task { await client._dispatchSee(built) }`.
    func _dispatchSee(_ built: SeeBuilt) {
        guard let state = modules.state("errors", as: ErrorsState.self) else { return }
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
        if !state.seeLimiter.shouldSend(ev) { return }
        if let sink = state.seeSink {
            sink(ev)
            return
        }
        send(event: ev)
    }
}
