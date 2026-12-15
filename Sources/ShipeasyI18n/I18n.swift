import Foundation
import ShipeasyCore

// URLRequest lives in FoundationNetworking on non-Apple platforms (Linux).
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - i18n: published strings, plurals, locale-bound formatters
//
// Parity with sdk-ruby 4.9.1 / sdk-ts 9.7.0 (shipeasy ops #743 / #744 / #740).
//
// A profile's strings are published PROFILE-WIDE into one blob, served by
// `GET {cdnBaseURL}/sdk/i18n/strings?profile=<profile>` with the public client
// key — the same route the browser loader uses. There is no sub-profile unit.
//
// `t()` is synchronous on purpose: a SwiftUI body or a table cell cannot await.
// It reads an in-process cache that `loadStrings()` fills (or that a `t()` miss
// fills in the background), so it can never block a render and never throws —
// until a blob has landed it returns the key, the same fallback every other SDK
// gives for a missing key.
//
// There are no HTML tag helpers here (inline data / loader script / head tags):
// those exist for server-rendered pages, and a native app has no <head>.
//
// This is the i18n module: add `I18nModule(profile:)` to
// `configureClient(clientKey:modules:)`. The profile is a module option, never
// a separate init.

/// The i18n module: `loadStrings`, `t`, `locale` and `format`. Pass it to
/// `configureClient(clientKey:modules:)`.
///
/// - `profile`: the profile `t()` translates from (`"ru:prod"`; default: the
///   project's default profile). Naming one also fetches its strings at
///   launch; without one nothing is fetched until the first `t()`.
/// - `cdnBaseURL`: where the strings are served.
/// - `cacheTTL`: seconds a fetched copy is reused before a refresh.
public struct I18nModule: ShipeasyModule, ShipeasyModuleFactory {
    public let name = "i18n"
    public let profile: String?
    public let cdnBaseURL: URL
    public let cacheTTL: TimeInterval

    public init(
        profile: String? = nil,
        cdnBaseURL: URL = URL(string: "https://cdn.shipeasy.ai")!,
        cacheTTL: TimeInterval = 60
    ) {
        self.profile = profile
        self.cdnBaseURL = cdnBaseURL
        self.cacheTTL = cacheTTL
    }

    package func makeState(
        _ context: ModuleContext,
        dependencies: [String: any ShipeasyModuleState]
    ) -> any ShipeasyModuleState {
        // `default` is the edge's alias for the project's default profile — the
        // same default sdk-ruby's `config.profile` carries.
        let named = (profile?.isEmpty == false) ? profile : nil
        return I18nStore(
            clientKey: context.clientKey,
            defaultProfile: named ?? "default",
            cdnBaseURL: cdnBaseURL,
            ttl: max(0, cacheTTL),
            networkEnabled: context.networkEnabled,
            transport: context.transport,
            prefetchAtLaunch: profile != nil
        )
    }

    static func warnMissing(_ api: String) {
        MissingModule.warn("i18n", api: api, add: "I18nModule()", from: "ShipeasyI18n")
    }
}

extension ShipeasyClient {
    /// The configured i18n strings cache, or nil without ``I18nModule``.
    nonisolated var i18nStore: I18nStore? { modules.state("i18n", as: I18nStore.self) }

    /// Fetch the published strings for `profile` (default: the configured
    /// `profile`) with the client key, so ``t(_:fallback:_:profile:)`` can resolve them.
    /// A copy younger than the module's `cacheTTL` is reused unless `force`.
    /// Returns whether strings are available; a failed fetch keeps the last
    /// good copy, logs at warn, and never throws. `I18nModule(profile:)`
    /// already starts this at launch — await it before the first render to
    /// avoid a frame of raw keys. Without ``I18nModule``: one warning, `false`.
    @discardableResult
    nonisolated public func loadStrings(profile: String? = nil, force: Bool = false) async -> Bool {
        guard let store = i18nStore else {
            I18nModule.warnMissing("loadStrings")
            return false
        }
        return await store.load(profile ?? store.defaultProfile, force: force)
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
    /// - Without ``I18nModule``: one warning, then the not-loaded result (the
    ///   rendered fallback, or the key).
    nonisolated public func t(
        _ key: String, fallback: String? = nil, _ variables: [String: Any] = [:], profile: String? = nil
    ) -> String {
        guard let store = i18nStore else {
            I18nModule.warnMissing("t")
            let p = profile ?? "default"
            return I18n.translate(key, fallback: fallback, variables, blob: nil, profile: p)
        }
        let p = profile ?? store.defaultProfile
        store.refreshIfNeeded(p)
        return I18n.translate(key, fallback: fallback, variables, blob: store.blob(p), profile: p)
    }

    /// The BCP 47 locale `profile` serves: the fetched blob's `locale`, else the
    /// profile's language (`ru` for `ru:prod`), else `en`.
    nonisolated public func locale(profile: String? = nil) -> String {
        guard let store = i18nStore else {
            I18nModule.warnMissing("locale")
            return I18n.locale(blob: nil, profile: profile ?? "default")
        }
        let p = profile ?? store.defaultProfile
        return I18n.locale(blob: store.blob(p), profile: p)
    }

    /// Date / time / number / currency / list / relative formatters bound to
    /// ``locale(profile:)``: `client.format().date(d)`, `.currency(10, code: "EUR")`.
    nonisolated public func format(profile: String? = nil) -> I18nFormat {
        I18nFormat(locale: locale(profile: profile))
    }
}

/// One profile's published strings: `{ "locale": "ru", "strings": { key: value } }`.
struct I18nBlob: Sendable {
    let locale: String?
    let strings: [String: String]

    /// Decode the wire blob. Non-string values are dropped rather than
    /// stringified — a value the dashboard can't produce is not one to render.
    static func decode(_ data: Data) -> I18nBlob? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        var strings: [String: String] = [:]
        if let raw = root["strings"] as? [String: Any] {
            for (k, v) in raw { if let s = v as? String { strings[k] = s } }
        }
        let locale = (root["locale"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return I18nBlob(locale: locale, strings: strings)
    }
}

/// The per-profile strings cache behind `ShipeasyClient.t(...)`. A `final class`
/// behind a lock (not actor state) so `t()` can stay synchronous and
/// `nonisolated`: an actor hop would force every caller to `await` a string.
final class I18nStore: ShipeasyModuleState, @unchecked Sendable {
    private struct Entry {
        var blob: I18nBlob?
        var fetchedAt: Date?
        var attemptedAt: Date?
        var inFlight = false
    }

    let defaultProfile: String
    let cdnBaseURL: URL
    let ttl: TimeInterval
    private let clientKey: String
    private let networkEnabled: Bool
    private let transport: ShipeasyClient.Transport
    private let now: @Sendable () -> Date
    /// The app named a profile, so its strings are fetched at launch.
    private let prefetchAtLaunch: Bool

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    init(
        clientKey: String,
        defaultProfile: String,
        cdnBaseURL: URL,
        ttl: TimeInterval,
        networkEnabled: Bool,
        transport: @escaping ShipeasyClient.Transport,
        prefetchAtLaunch: Bool = false,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.prefetchAtLaunch = prefetchAtLaunch
        self.clientKey = clientKey
        self.defaultProfile = defaultProfile
        self.cdnBaseURL = cdnBaseURL
        self.ttl = ttl
        self.networkEnabled = networkEnabled
        self.transport = transport
        self.now = now
    }

    /// An app that names its i18n profile gets its strings fetched at launch.
    /// Without one, nothing is fetched until the first `t()` — an app that
    /// never translates pays no i18n request.
    func onConfigured(_ client: ShipeasyClient) {
        guard prefetchAtLaunch else { return }
        let profile = defaultProfile
        Task { [self] in _ = await self.load(profile, force: false) }
    }

    func blob(_ profile: String) -> I18nBlob? {
        lock.lock(); defer { lock.unlock() }
        return entries[profile]?.blob
    }

    /// Fetch `profile`'s blob unless a copy younger than the TTL is cached (or
    /// `force`). Returns whether a blob is available afterwards. A failed fetch
    /// keeps the last good blob — stale copy beats raw keys on screen — and is
    /// logged at warn; it never throws.
    @discardableResult
    func load(_ profile: String, force: Bool) async -> Bool {
        guard begin(profile, force: force) else { return true }
        return finish(profile, await fetch(profile))
    }

    // The lock is only ever taken in these synchronous helpers — never held
    // across the `await` (NSLock is unavailable from async contexts).
    private func begin(_ profile: String, force: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var e = entries[profile] ?? Entry()
        if !force, e.blob != nil, let at = e.fetchedAt, now().timeIntervalSince(at) < ttl {
            return false
        }
        e.attemptedAt = now()
        e.inFlight = true
        entries[profile] = e
        return true
    }

    private func finish(_ profile: String, _ fetched: I18nBlob?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var e = entries[profile] ?? Entry()
        e.inFlight = false
        if let fetched {
            e.blob = fetched
            e.fetchedAt = now()
        }
        entries[profile] = e
        return e.blob != nil
    }

    /// Called from `t()` on every read: when the profile has no blob, or its
    /// blob outlived the TTL, start ONE background fetch. `attemptedAt` gates
    /// retries to once per TTL so a failing endpoint isn't hammered from a
    /// render loop.
    func refreshIfNeeded(_ profile: String) {
        guard networkEnabled else { return }
        // Claim the fetch (inFlight) under the same lock as the check, so a
        // burst of `t()` calls from one render starts exactly one request.
        let go: Bool = {
            lock.lock(); defer { lock.unlock() }
            var e = entries[profile] ?? Entry()
            if e.inFlight { return false }
            if let at = e.attemptedAt, now().timeIntervalSince(at) < ttl { return false }
            if e.blob != nil, let at = e.fetchedAt, now().timeIntervalSince(at) < ttl { return false }
            e.attemptedAt = now()
            e.inFlight = true
            entries[profile] = e
            return true
        }()
        guard go else { return }
        let profile = profile
        Task { [self] in _ = self.finish(profile, await self.fetch(profile)) }
    }

    private func fetch(_ profile: String) async -> I18nBlob? {
        // Same egress master switch as /sdk/evaluate and /collect: an offline
        // client (the default outside production) makes no request at all.
        guard networkEnabled else { return nil }
        var comps = URLComponents(
            url: cdnBaseURL.appendingPathComponent("/sdk/i18n/strings"),
            resolvingAgainstBaseURL: false
        )
        comps?.queryItems = [URLQueryItem(name: "profile", value: profile)]
        guard let url = comps?.url else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue(clientKey, forHTTPHeaderField: "X-SDK-Key")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, http) = try await transport(req)
            guard (200..<300).contains(http.statusCode), let blob = I18nBlob.decode(data) else {
                Log.warn("i18n: /sdk/i18n/strings returned HTTP \(http.statusCode) for profile \(profile)")
                return nil
            }
            return blob
        } catch {
            Log.warn("i18n: failed to fetch strings for profile \(profile): \(error)")
            return nil
        }
    }

    /// Test seam: install a blob as if it had just been fetched.
    func seed(_ profile: String, _ blob: I18nBlob) {
        lock.lock(); defer { lock.unlock() }
        var e = entries[profile] ?? Entry()
        e.blob = blob
        e.fetchedAt = now()
        e.attemptedAt = now()
        entries[profile] = e
    }
}

// MARK: - Locale + translate

enum I18n {
    /// BCP 47 locale for a profile: the blob's `locale` if one was fetched, else
    /// the profile's language (`ru` for `ru:prod`), else `en`.
    static func locale(blob: I18nBlob?, profile: String) -> String {
        if let l = blob?.locale { return l }
        return localeFromProfile(profile) ?? "en"
    }

    /// Profiles are named `<locale>:<env>` (`ru:prod`, `pt-BR:staging`), so the
    /// profile says which language it serves. Same rule as sdk-ts and the CDN
    /// loader: a head that isn't a BCP 47-shaped tag (a custom `marketing`
    /// profile, the `default` alias) names no locale.
    static func localeFromProfile(_ profile: String?) -> String? {
        let head = (profile ?? "").split(separator: ":", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        guard head.range(of: "^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*$", options: .regularExpression) != nil else {
            return nil
        }
        return head
    }

    /// The `t()` body, given whatever blob is cached (nil = not loaded). Same
    /// contract as sdk-ts `i18n.t(key, fallback, vars)` and sdk-ruby
    /// `Shipeasy::I18n.t`: a missing key — or no strings at all yet — renders
    /// `fallback` through the same message formatter, so the
    /// first frame before `loadStrings()` lands shows real copy, not a key.
    /// With no fallback, the key.
    static func translate(
        _ key: String, fallback: String?, _ variables: [String: Any], blob: I18nBlob?, profile: String
    ) -> String {
        let loc = locale(blob: blob, profile: profile)
        // Plurals: a numeric `count` tries key.<category>, key.other, then key.
        let found = blob.flatMap { b in Plurals.candidateKeys(key, variables, loc).first { b.strings[$0] != nil } }
        let value = found.flatMap { blob?.strings[$0] } ?? fallback ?? key
        // One code path for values AND fallbacks: `{{var}}`, `{var}` and the
        // ICU number/date/plural/selectordinal/select subset (I18nMessage.swift).
        return I18nMessage.format(value, variables, locale: loc)
    }
}

// MARK: - Plurals (port of sdk-ruby's Shipeasy::I18n::Plurals)
//
// Suffix keys — with a numeric `count`, `t("q.count", ["count": 5])` looks up
// `q.count.<category>` (zero/one/two/few/many/other), then `q.count.other`,
// then `q.count`. ICU `plural` / `selectordinal` blocks inside a value are
// rendered by I18nMessage, which picks their branch from the tables below.
//
// The CLDR cardinal and ordinal rules are inlined (not `.stringsdict`, not
// ICU): the blob comes from the dashboard, not the app bundle, and the table
// must match every other SDK byte for byte. Any locale not in a table uses the
// English rule.
enum Plurals {
    typealias Rule = @Sendable (_ n: Double, _ i: Int, _ int: Bool) -> String

    static let oneOther: Rule = { _, i, int in int && i == 1 ? "one" : "other" }
    static let other: Rule = { _, _, _ in "other" }
    static let zeroOne: Rule = { _, i, _ in i == 0 || i == 1 ? "one" : "other" } // fr, pt
    static let eastSlavic: Rule = { _, i, int in
        guard int else { return "other" }
        let m10 = i % 10, m100 = i % 100
        if m10 == 1 && m100 != 11 { return "one" }
        if (2...4).contains(m10) && !(12...14).contains(m100) { return "few" }
        return "many"
    }
    static let polish: Rule = { _, i, int in
        guard int else { return "other" }
        let m10 = i % 10, m100 = i % 100
        if i == 1 { return "one" }
        if (2...4).contains(m10) && !(12...14).contains(m100) { return "few" }
        return "many"
    }
    static let czech: Rule = { _, i, int in
        guard int else { return "many" }
        if i == 1 { return "one" }
        if (2...4).contains(i) { return "few" }
        return "other"
    }
    static let arabic: Rule = { _, i, int in
        guard int else { return "other" }
        let m100 = i % 100
        if i == 0 { return "zero" }
        if i == 1 { return "one" }
        if i == 2 { return "two" }
        if (3...10).contains(m100) { return "few" }
        if (11...99).contains(m100) { return "many" }
        return "other"
    }

    static let rules: [String: Rule] = [
        "en": oneOther, "de": oneOther, "nl": oneOther, "sv": oneOther,
        "da": oneOther, "nb": oneOther, "no": oneOther, "fi": oneOther,
        "et": oneOther, "it": oneOther, "es": oneOther, "ca": oneOther,
        "el": oneOther, "hu": oneOther, "tr": oneOther, "bg": oneOther,
        "he": oneOther,
        "fr": zeroOne, "pt": zeroOne,
        "ru": eastSlavic, "uk": eastSlavic, "be": eastSlavic,
        "pl": polish,
        "cs": czech, "sk": czech,
        "ar": arabic,
        "ja": other, "zh": other, "ko": other, "vi": other, "th": other,
        "id": other, "ms": other,
    ]

    /// CLDR cardinal category of `n` in `locale` (`ru`, `ru-RU`, `ru_RU` or a
    /// `ru:prod` profile name all mean Russian).
    static func category(_ locale: String, _ n: Double) -> String {
        let (lang, a, i, int) = operands(locale, n)
        return (rules[lang] ?? oneOther)(a, i, int)
    }

    // CLDR ordinal rules (`selectordinal`), for every language the cardinal
    // table covers; the ones not listed here are `other`-only in CLDR.
    static let ordinalEnglish: Rule = { _, i, int in
        guard int else { return "other" }
        let m10 = i % 10, m100 = i % 100
        if m10 == 1 && m100 != 11 { return "one" }
        if m10 == 2 && m100 != 12 { return "two" }
        if m10 == 3 && m100 != 13 { return "few" }
        return "other"
    }
    static let ordinalOneIsOne: Rule = { _, i, int in int && i == 1 ? "one" : "other" } // fr, ms, vi
    static let ordinalSwedish: Rule = { _, i, int in
        let m10 = i % 10, m100 = i % 100
        return int && (m10 == 1 || m10 == 2) && m100 != 11 && m100 != 12 ? "one" : "other"
    }
    static let ordinalItalian: Rule = { _, i, int in
        int && [8, 11, 80, 800].contains(i) ? "many" : "other"
    }
    static let ordinalCatalan: Rule = { _, i, int in
        guard int else { return "other" }
        switch i {
        case 1, 3: return "one"
        case 2: return "two"
        case 4: return "few"
        default: return "other"
        }
    }
    static let ordinalHungarian: Rule = { _, i, int in int && (i == 1 || i == 5) ? "one" : "other" }
    static let ordinalUkrainian: Rule = { _, i, int in
        int && i % 10 == 3 && i % 100 != 13 ? "few" : "other"
    }
    static let ordinalBelarusian: Rule = { _, i, int in
        let m10 = i % 10, m100 = i % 100
        return int && (m10 == 2 || m10 == 3) && m100 != 12 && m100 != 13 ? "few" : "other"
    }

    static let ordinalRules: [String: Rule] = [
        "en": ordinalEnglish,
        "sv": ordinalSwedish,
        "it": ordinalItalian,
        "ca": ordinalCatalan,
        "hu": ordinalHungarian,
        "fr": ordinalOneIsOne, "ms": ordinalOneIsOne, "vi": ordinalOneIsOne,
        "uk": ordinalUkrainian,
        "be": ordinalBelarusian,
        "de": other, "nl": other, "da": other, "nb": other, "no": other,
        "fi": other, "et": other, "es": other, "el": other, "tr": other,
        "bg": other, "he": other, "pt": other, "ru": other, "pl": other,
        "cs": other, "sk": other, "ar": other, "ja": other, "zh": other,
        "ko": other, "th": other, "id": other,
    ]

    /// CLDR ordinal category of `n` in `locale` (`selectordinal`): `en` 1 → one
    /// ("1st"), 2 → two, 3 → few, 11 → other. Unknown locales use English.
    static func ordinalCategory(_ locale: String, _ n: Double) -> String {
        let (lang, a, i, int) = operands(locale, n)
        return (ordinalRules[lang] ?? ordinalEnglish)(a, i, int)
    }

    private static func operands(_ locale: String, _ n: Double) -> (String, Double, Int, Bool) {
        let lang = locale.split(whereSeparator: { $0 == ":" || $0 == "_" || $0 == "-" })
            .first.map { $0.lowercased() } ?? ""
        let a = abs(n)
        let int = a == a.rounded(.down)
        // Clamp before Int(): a huge count must pick a category, not trap.
        let i = a < 1e15 ? Int(a.rounded(.down)) : Int(1e15)
        return (lang, a, i, int)
    }

    /// A finite number from a variable value, else nil. A boolean is excluded
    /// on purpose: `true` is not a count. Strings are not numbers here (the
    /// suffix-key lookup has always ignored them); the message formatter adds
    /// numeric strings on top.
    static func number(_ v: Any?, allowNonFinite: Bool = false) -> Double? {
        guard let v = I18nMessage.unwrap(v) else { return nil }
        if isBool(v) { return nil }
        let d: Double?
        switch v {
        case let x as Int: d = Double(x)
        case let x as Int64: d = Double(x)
        case let x as Int32: d = Double(x)
        case let x as Int16: d = Double(x)
        case let x as Int8: d = Double(x)
        case let x as UInt: d = Double(x)
        case let x as UInt64: d = Double(x)
        case let x as UInt32: d = Double(x)
        case let x as UInt16: d = Double(x)
        case let x as UInt8: d = Double(x)
        case let x as Double: d = x
        case let x as Float: d = Double(x)
        case let x as Decimal: d = NSDecimalNumber(decimal: x).doubleValue
        default: d = nil
        }
        guard let d, allowNonFinite || d.isFinite else { return nil }
        return d
    }

    /// A Swift `Bool`, or an NSNumber that holds a boolean (what
    /// JSONSerialization returns for `true`). `v is Bool` alone is wrong both
    /// ways: on Darwin an NSNumber `1` from JSON bridges to `Bool` too.
    static func isBool(_ v: Any) -> Bool {
        if type(of: v) == Bool.self { return true }
        // A real NSNumber object, not a Swift Int that would bridge to one.
        guard type(of: v) is NSNumber.Type, let n = v as? NSNumber else { return false }
        #if canImport(Darwin)
        return CFGetTypeID(n as CFTypeRef) == CFBooleanGetTypeID()
        #else
        return String(cString: n.objCType) == "c"
        #endif
    }

    /// Keys to try, in order, for `key` given the variables.
    static func candidateKeys(_ key: String, _ variables: [String: Any], _ locale: String) -> [String] {
        guard let n = number(variables["count"]) else { return [key] }
        let cat = category(locale, n)
        return cat == "other" ? ["\(key).other", key] : ["\(key).\(cat)", "\(key).other", key]
    }
}

// MARK: - Locale-bound formatters

/// `list(_:type:)` joiner: "a, b and c" / "a, b or c".
public enum I18nListType: Sendable {
    case and
    case or
}

/// Unit for an amount passed to `relative(_:unit:numeric:)`.
public enum I18nRelativeUnit: String, Sendable, CaseIterable {
    case year, quarter, month, week, day, hour, minute, second
}

/// `.auto` names the near cases ("yesterday", "now", "last month"); `.always`
/// keeps the number ("1 day ago").
public enum I18nRelativeNumeric: Sendable {
    case auto
    case always
}

/// Date / time / number / currency / list / relative-time formatting in one
/// locale — the profile's, via ``ShipeasyClient/format(profile:)`` — so copy in
/// Russian comes with Russian dates and numbers, not the device's. Foundation
/// formatters only (no extra dependency). Never throws: a bad date renders
/// "Invalid Date" (what sdk-ts's `Intl` path returns), an unknown locale formats
/// with Foundation's root data, and anything a platform can't render natively
/// falls back to a plain English rendering.
public struct I18nFormat: Sendable {
    /// The BCP 47 locale every method formats in.
    public let locale: String

    public init(locale: String) { self.locale = locale }

    static let invalidDate = "Invalid Date"

    /// The locale's short numeric date (`12/11/26`, `11.12.2026`).
    public func date(_ value: Date, style: DateFormatter.Style = .short, timeZone: TimeZone? = nil) -> String {
        guard value.timeIntervalSince1970.isFinite else { return I18nFormat.invalidDate }
        return FormatterCache.shared.dateString(value, locale: locale, date: style, time: .none, timeZone: timeZone)
    }

    /// An ISO 8601 string (`2026-12-11`, `2026-12-11T12:00:00Z`); "Invalid Date"
    /// when it doesn't parse.
    public func date(_ iso8601: String, style: DateFormatter.Style = .short, timeZone: TimeZone? = nil) -> String {
        guard let d = I18nFormat.parseISO(iso8601) else { return I18nFormat.invalidDate }
        return date(d, style: style, timeZone: timeZone)
    }

    /// Time of day — hour and minute by default (`12:00 PM`, `12:00`).
    public func time(_ value: Date, style: DateFormatter.Style = .short, timeZone: TimeZone? = nil) -> String {
        guard value.timeIntervalSince1970.isFinite else { return I18nFormat.invalidDate }
        return FormatterCache.shared.dateString(value, locale: locale, date: .none, time: style, timeZone: timeZone)
    }

    /// A decimal number with the locale's grouping and separator (`1,234,567.5`,
    /// `1 234 567,5`). Up to three fraction digits by default, like `Intl`.
    public func number(_ value: Double, minimumFractionDigits: Int? = nil, maximumFractionDigits: Int? = nil) -> String {
        FormatterCache.shared.numberString(
            value, locale: locale, style: .decimal, currencyCode: nil,
            minFraction: minimumFractionDigits, maxFraction: maximumFractionDigits
        ) ?? "\(value)"
    }

    /// Integer overload so an `Int` count needs no `Double(...)` at the call site.
    public func number<T: BinaryInteger>(_ value: T) -> String {
        number(Double(value))
    }

    /// `{n, number, percent}`: `0.25` → `25%` (`25 %` in `de` / `ru`).
    func percent(_ value: Double) -> String {
        FormatterCache.shared.numberString(
            value, locale: locale, style: .percent, currencyCode: nil, minFraction: nil, maxFraction: nil
        ) ?? "\(value * 100)%"
    }

    /// `{d, date}` with no style: what `Intl.DateTimeFormat(locale)` prints by
    /// default — the CLDR `yMd` skeleton, a four-digit year (`3/5/2026`,
    /// `5.3.2026`, `05.03.2026`), not the two-digit `.short` style.
    func defaultDate(_ value: Date) -> String {
        guard value.timeIntervalSince1970.isFinite else { return I18nFormat.invalidDate }
        return FormatterCache.shared.dateString(value, locale: locale, template: "yMd")
    }

    /// `{d, time}` with no style: `Intl`'s `{ hour: "numeric", minute: "2-digit" }`
    /// (the `jmm` skeleton — `12:00 PM`, `12:00`).
    func defaultTime(_ value: Date) -> String {
        guard value.timeIntervalSince1970.isFinite else { return I18nFormat.invalidDate }
        return FormatterCache.shared.dateString(value, locale: locale, template: "jmm")
    }

    /// A money amount in ISO 4217 `code` (`€10.00`, `10,00 €`). A malformed
    /// code renders the plain number followed by the code.
    public func currency(_ value: Double, code: String) -> String {
        let fallback = "\(number(value)) \(code)".trimmingCharacters(in: .whitespaces)
        guard code.range(of: "^[A-Za-z]{3}$", options: .regularExpression) != nil else { return fallback }
        return FormatterCache.shared.numberString(
            value, locale: locale, style: .currency, currencyCode: code.uppercased(),
            minFraction: nil, maxFraction: nil
        ) ?? fallback
    }

    /// A list joined the locale's way: "a, b and c" (or "a, b or c").
    public func list(_ items: [String], type: I18nListType = .and) -> String {
        if items.isEmpty { return "" }
        #if canImport(Darwin)
        // Foundation's ICU list patterns. Darwin-only: corelibs-foundation on
        // Linux has historically shipped list/relative formatters as
        // unimplemented stubs that trap, so it gets the English fallback.
        let loc = Locale(identifier: locale)
        switch type {
        case .and: return items.formatted(.list(type: .and, width: .standard).locale(loc))
        case .or: return items.formatted(.list(type: .or, width: .standard).locale(loc))
        }
        #else
        return I18nFormat.englishList(items, type: type)
        #endif
    }

    /// An amount of `unit` relative to now: `relative(-1, unit: .day)` →
    /// "yesterday" (or "1 day ago" with `numeric: .always`). Fractional amounts
    /// round to the nearest whole unit.
    public func relative(_ value: Double, unit: I18nRelativeUnit, numeric: I18nRelativeNumeric = .auto) -> String {
        guard value.isFinite else { return I18nFormat.invalidDate }
        let n = abs(value) < 1e15 ? Int(value.rounded()) : (value < 0 ? -Int(1e15) : Int(1e15))
        #if canImport(Darwin)
        return FormatterCache.shared.relativeString(n, unit: unit, locale: locale, numeric: numeric)
        #else
        return I18nFormat.englishRelative(n, unit: unit, numeric: numeric)
        #endif
    }

    /// `date` relative to `now`, in the largest unit the distance reaches one of
    /// (year > month > week > day > hour > minute > second), like sdk-ts.
    public func relative(_ date: Date, now: Date = Date(), numeric: I18nRelativeNumeric = .auto) -> String {
        let diff = date.timeIntervalSince(now)
        guard diff.isFinite else { return I18nFormat.invalidDate }
        for (unit, secs) in I18nFormat.relativeUnits where abs(diff) >= secs || unit == .second {
            return relative((diff / secs).rounded(), unit: unit, numeric: numeric)
        }
        return relative(0, unit: .second, numeric: numeric)
    }

    /// An ISO 8601 date relative to `now`; "Invalid Date" when it doesn't parse.
    public func relative(_ iso8601: String, now: Date = Date(), numeric: I18nRelativeNumeric = .auto) -> String {
        guard let d = I18nFormat.parseISO(iso8601) else { return I18nFormat.invalidDate }
        return relative(d, now: now, numeric: numeric)
    }

    // Largest unit first; same thresholds as sdk-ts (a month is 30 days).
    static let relativeUnits: [(I18nRelativeUnit, Double)] = [
        (.year, 365 * 86_400),
        (.month, 30 * 86_400),
        (.week, 7 * 86_400),
        (.day, 86_400),
        (.hour, 3_600),
        (.minute, 60),
        (.second, 1),
    ]

    static func parseISO(_ s: String) -> Date? {
        let full = ISO8601DateFormatter()
        if let d = full.date(from: s) { return d }
        full.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = full.date(from: s) { return d }
        full.formatOptions = [.withFullDate]
        return full.date(from: s)
    }

    // MARK: English fallbacks (platforms without the native formatter)

    static func englishList(_ items: [String], type: I18nListType) -> String {
        let word = type == .and ? "and" : "or"
        switch items.count {
        case 0: return ""
        case 1: return items[0]
        case 2: return "\(items[0]) \(word) \(items[1])"
        default: return items.dropLast().joined(separator: ", ") + ", \(word) " + items[items.count - 1]
        }
    }

    static func englishRelative(_ n: Int, unit: I18nRelativeUnit, numeric: I18nRelativeNumeric) -> String {
        let u = unit.rawValue
        if numeric == .auto {
            switch (unit, n) {
            case (.second, 0): return "now"
            case (.day, 0): return "today"
            case (.day, -1): return "yesterday"
            case (.day, 1): return "tomorrow"
            case (_, 0): return "this \(u)"
            case (.year, -1), (.quarter, -1), (.month, -1), (.week, -1): return "last \(u)"
            case (.year, 1), (.quarter, 1), (.month, 1), (.week, 1): return "next \(u)"
            default: break
            }
        }
        let count = abs(n)
        let label = count == 1 ? u : "\(u)s"
        return n < 0 ? "\(count) \(label) ago" : "in \(count) \(label)"
    }
}

/// Formatter construction is the expensive part; formatting happens in loops
/// (table cells), so reuse one per (kind, locale, options). Formatting runs
/// under the lock — Foundation formatters are not documented thread-safe on
/// every platform, and the critical section is microseconds. Bounded so a
/// caller passing ever-changing options can't grow it forever.
final class FormatterCache: @unchecked Sendable {
    static let shared = FormatterCache()
    private let lock = NSLock()
    private var cache: [String: AnyObject] = [:]
    private let maxCached = 200

    private func get<T: AnyObject>(_ id: String, _ make: () -> T) -> T {
        if let hit = cache[id] as? T { return hit }
        if cache.count >= maxCached { cache.removeAll() }
        let f = make()
        cache[id] = f
        return f
    }

    func dateString(
        _ value: Date, locale: String, date: DateFormatter.Style, time: DateFormatter.Style, timeZone: TimeZone?
    ) -> String {
        lock.lock(); defer { lock.unlock() }
        let id = "dt|\(locale)|\(date.rawValue)|\(time.rawValue)|\(timeZone?.identifier ?? "")"
        let f: DateFormatter = get(id) {
            let f = DateFormatter()
            f.locale = Locale(identifier: locale)
            f.dateStyle = date
            f.timeStyle = time
            if let timeZone { f.timeZone = timeZone }
            return f
        }
        return f.string(from: value)
    }

    /// A date from a CLDR skeleton (`yMd`), resolved to the locale's own
    /// pattern — the skeleton `Intl.DateTimeFormat` uses for its defaults.
    func dateString(_ value: Date, locale: String, template: String) -> String {
        lock.lock(); defer { lock.unlock() }
        let f: DateFormatter = get("tpl|\(locale)|\(template)") {
            let f = DateFormatter()
            f.locale = Locale(identifier: locale)
            f.setLocalizedDateFormatFromTemplate(template)
            return f
        }
        return f.string(from: value)
    }

    func numberString(
        _ value: Double, locale: String, style: NumberFormatter.Style, currencyCode: String?,
        minFraction: Int?, maxFraction: Int?
    ) -> String? {
        lock.lock(); defer { lock.unlock() }
        let id = "num|\(locale)|\(style.rawValue)|\(currencyCode ?? "")|\(minFraction ?? -1)|\(maxFraction ?? -1)"
        let f: NumberFormatter = get(id) {
            let f = NumberFormatter()
            f.locale = Locale(identifier: locale)
            f.numberStyle = style
            if let currencyCode { f.currencyCode = currencyCode }
            // Ties round away from zero, like Intl (`halfExpand`) — Foundation's
            // default is banker's rounding, so `2.5` would print `2`, not `3`.
            f.roundingMode = .halfUp
            if let minFraction { f.minimumFractionDigits = max(0, minFraction) }
            if let maxFraction { f.maximumFractionDigits = max(0, maxFraction) }
            // A min above the max would make the formatter's output undefined.
            if f.minimumFractionDigits > f.maximumFractionDigits {
                f.maximumFractionDigits = f.minimumFractionDigits
            }
            return f
        }
        return f.string(from: NSNumber(value: value))
    }

    #if canImport(Darwin)
    func relativeString(_ n: Int, unit: I18nRelativeUnit, locale: String, numeric: I18nRelativeNumeric) -> String {
        lock.lock(); defer { lock.unlock() }
        let id = "rel|\(locale)|\(numeric == .auto ? "auto" : "always")"
        let f: RelativeDateTimeFormatter = get(id) {
            let f = RelativeDateTimeFormatter()
            f.locale = Locale(identifier: locale)
            f.unitsStyle = .full
            // `.named` is what turns -1 day into "yesterday" (Intl's numeric: "auto").
            f.dateTimeStyle = numeric == .auto ? .named : .numeric
            return f
        }
        var c = DateComponents()
        switch unit {
        case .year: c.year = n
        case .quarter: c.month = n * 3
        case .month: c.month = n
        case .week: c.weekOfMonth = n
        case .day: c.day = n
        case .hour: c.hour = n
        case .minute: c.minute = n
        case .second: c.second = n
        }
        return f.localizedString(from: c)
    }
    #endif
}
