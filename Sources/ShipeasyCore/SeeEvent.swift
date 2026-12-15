import Foundation

// MARK: - The `/collect` error event (shared by see() and internal reporting)
//
// Core owns the wire shape of a `type:"error"` event plus its sanitizer and
// spam limiter, because two callers build one: the ShipeasyErrors module's
// public `see()` chain (customer's project) and core's own InternalReport
// channel (SDK-internal bugs, Shipeasy's project). The fluent `see()` API lives
// in ShipeasyErrors (See.swift there).
//
// Mirrors `@shipeasy/sdk` (`packages/ts-sdk/src/see/core.ts`).

// MARK: Limits (mirror core.ts; kept in sync with the worker's /collect)

package let SEE_MAX_MESSAGE = 500
package let SEE_MAX_STACK = 8000
package let SEE_MAX_SUBJECT = 200
package let SEE_MAX_EXTRA_VALUE = 200
package let SEE_MAX_EXTRA_KEYS = 20
package let SEE_DEDUP_WINDOW_MS: Double = 30_000
package let SEE_MAX_PER_PROCESS = 25

package func seeTruncate(_ s: String, _ limit: Int) -> String {
    s.count <= limit ? s : String(s.prefix(limit))
}

/// Drop nil values, keep only String / finite-number / Bool, truncate string
/// values to 200 chars, cap at 20 keys (insertion order). Returns nil if nothing
/// was kept so the field can be omitted.
package func sanitizeExtras(_ extras: [String: Any]?) -> [String: Any]? {
    guard let extras, !extras.isEmpty else { return nil }
    var out: [String: Any] = [:]
    var n = 0
    // Preserve a stable order so the key cap is deterministic.
    for key in extras.keys.sorted() {
        if n >= SEE_MAX_EXTRA_KEYS { break }
        let v = extras[key]
        // Drop nil / NSNull.
        guard let v, !(v is NSNull) else { continue }
        if let b = v as? Bool {
            out[key] = b
        } else if let s = v as? String {
            out[key] = seeTruncate(s, SEE_MAX_EXTRA_VALUE)
        } else if let d = v as? Double {
            if d.isFinite { out[key] = d } else { continue }
        } else if let i = v as? Int {
            out[key] = i
        } else if let n2 = v as? NSNumber {
            // NSNumber covers bridged Int/Double/Bool from `[String: Any]`. The
            // CFBoolean type-id check (distinguishing a bridged Bool) is Apple-only;
            // on Linux a real Bool already matched `v as? Bool` above, so the
            // NSNumber here is numeric.
            #if canImport(Darwin)
            if CFGetTypeID(n2) == CFBooleanGetTypeID() {
                out[key] = n2.boolValue
            } else {
                let dd = n2.doubleValue
                if dd.isFinite { out[key] = n2 } else { continue }
            }
            #else
            let dd = n2.doubleValue
            if dd.isFinite { out[key] = n2 } else { continue }
            #endif
        } else {
            continue
        }
        n += 1
    }
    return out.isEmpty ? nil : out
}

/// Correlation token length cap — bounds the join keyspace. Mirrored server-side.
package let SEE_MAX_CORRELATION = 64

/// `^[A-Za-z0-9-]{8,64}$` — the token shape ingest accepts. Checked by hand
/// (ASCII scalars) so it behaves identically on Apple and Linux Foundation.
package func isValidCorrelationId(_ token: String) -> Bool {
    let scalars = token.unicodeScalars
    guard scalars.count >= 8, scalars.count <= SEE_MAX_CORRELATION else { return false }
    for u in scalars {
        switch u.value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D: continue // 0-9 A-Z a-z -
        default: return false
        }
    }
    return true
}

// MARK: Wire event construction

/// The "problem" handed to `see()` — an `Error`, a named violation, or an
/// arbitrary string/value. Modelled as an enum so the chain is `Sendable`.
package enum SeeProblem: @unchecked Sendable {
    case error(Error)
    /// A non-exception problem; the name is its stable fingerprint.
    case violation(String)
    case message(String)
}

/// Build the `type:"error"` event accepted by POST /collect.
package func buildSeeEvent(
    _ problem: SeeProblem,
    subject: String,
    outcome: String,
    extras: [String: Any]?,
    side: String,
    sdkVersion: String,
    env: String?,
    correlationId: String? = nil
) -> [String: Any] {
    let errorType: String
    let message: String
    let kind: String
    var stack: String? = nil

    switch problem {
    case .violation(let name):
        errorType = name
        message = name
        kind = "violation"
    case .error(let e):
        errorType = String(describing: type(of: e))
        // Prefer a custom localized message; otherwise the default printout
        // (`"\(e)"` — for an enum this is e.g. `MyError.boom`, which is fine).
        // (`Error` always bridges to NSError, whose `localizedDescription` for a
        // plain Swift enum is the unhelpful "operation couldn't be completed"
        // form, so we don't fall back to it.)
        if let le = e as? LocalizedError, let d = le.errorDescription, !d.isEmpty {
            message = d
        } else if let c = (e as Any) as? CustomStringConvertible {
            message = c.description
        } else {
            message = "\(e)"
        }
        kind = "caught"
        // Swift has no per-throw stack by default. Capture the *current* call
        // stack at report time (best-effort, truncated). It points at the
        // see() call site, not the original throw, but is better than nothing.
        let frames = Thread.callStackSymbols
        if !frames.isEmpty { stack = frames.joined(separator: "\n") }
    case .message(let m):
        errorType = "Error"
        message = m
        kind = "caught"
    }

    var ev: [String: Any] = [
        "type": "error",
        "kind": kind,
        "error_type": seeTruncate(errorType.isEmpty ? "Error" : errorType, SEE_MAX_SUBJECT),
        "message": seeTruncate(message.isEmpty ? errorType : message, SEE_MAX_MESSAGE),
        "subject": seeTruncate(subject, SEE_MAX_SUBJECT),
        "outcome": seeTruncate(outcome, SEE_MAX_SUBJECT),
        "side": side,
        "sdk_version": sdkVersion,
        "ts": Int(Date().timeIntervalSince1970 * 1000),
    ]
    if let stack { ev["stack"] = seeTruncate(stack, SEE_MAX_STACK) }
    if let clean = sanitizeExtras(extras) { ev["extras"] = clean }
    if let env, !env.isEmpty { ev["env"] = env }
    // Only a well-formed token is emitted; anything else is dropped so ingest
    // never joins on garbage.
    if let correlationId, isValidCorrelationId(correlationId) {
        ev["correlation_id"] = correlationId
    }
    return ev
}

// MARK: Spam limiter (mirror SeeLimiter)

private func seeTopStackLine(_ stack: String?) -> String {
    guard let stack else { return "" }
    for raw in stack.split(separator: "\n") {
        let s = raw.trimmingCharacters(in: .whitespaces)
        if !s.isEmpty { return String(s.prefix(200)) }
    }
    return ""
}

/// Per-process spam guard: identical events within 30s collapse to one send; a
/// hard cap bounds total sends per process. Thread-safe.
package final class SeeLimiter: @unchecked Sendable {
    private let maxPerProcess: Int
    private let window: Double
    private let lock = NSLock()
    private var last: [String: Double] = [:]
    private var sent = 0

    package init(maxPerProcess: Int = SEE_MAX_PER_PROCESS, dedupWindowMs: Double = SEE_DEDUP_WINDOW_MS) {
        self.maxPerProcess = maxPerProcess
        self.window = dedupWindowMs
    }

    package func shouldSend(_ ev: [String: Any]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if sent >= maxPerProcess { return false }
        let key = [
            "\(ev["kind"] ?? "")",
            "\(ev["error_type"] ?? "")",
            String("\(ev["message"] ?? "")".prefix(200)),
            seeTopStackLine(ev["stack"] as? String),
        ].joined(separator: "|")
        let now = Date().timeIntervalSince1970 * 1000
        if let prev = last[key], now - prev < window { return false }
        last[key] = now
        sent += 1
        return true
    }
}
