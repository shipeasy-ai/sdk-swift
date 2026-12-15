import XCTest
@testable import Shipeasy
@testable import ShipeasyI18n

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// i18n parity with sdk-ruby 4.9.1 / sdk-ts 9.7.0 (shipeasy ops #743 / #744 /
/// #740): the client-key strings fetch, `t()` with plurals + ICU blocks +
/// `{{var}}`, `locale()`, and the locale-bound formatters. Plural vectors are
/// ported from sdk-ruby's `i18n_plurals_spec.rb`; formatter vectors from
/// sdk-ts's `i18n-format.test.ts`.
final class I18nTests: ShipeasyProdEnvTestCase {

    /// Serves `/sdk/i18n/strings` from a per-profile map and records requests.
    final class StringsStub: @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [URLRequest] = []
        var blobs: [String: [String: Any]]
        var status = 200
        var fail = false
        init(_ blobs: [String: [String: Any]]) { self.blobs = blobs }

        var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return _requests }
        var stringsRequests: [URLRequest] { requests.filter { $0.url?.path == "/sdk/i18n/strings" } }

        var transport: ShipeasyClient.Transport {
            { [self] req in
                lock.lock(); _requests.append(req); lock.unlock()
                let url = req.url!
                if url.path == "/sdk/i18n/strings" {
                    if fail { throw URLError(.notConnectedToInternet) }
                    let profile = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                        .queryItems?.first { $0.name == "profile" }?.value ?? ""
                    let body = blobs[profile] ?? ["strings": [String: String]()]
                    let data = try JSONSerialization.data(withJSONObject: body)
                    return (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
                }
                return (Data("{}".utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
    }

    final class MemStore: AnonymousStore, @unchecked Sendable {
        private let lock = NSLock()
        private var map: [String: String] = [:]
        func get(_ key: String) -> String? { lock.lock(); defer { lock.unlock() }; return map[key] }
        func set(_ key: String, _ value: String) { lock.lock(); defer { lock.unlock() }; map[key] = value }
    }

    private func client(
        _ stub: StringsStub, profile: String? = nil, network: Bool = true, ttl: TimeInterval = 60
    ) -> ShipeasyClient {
        ShipeasyClient(
            clientKey: "pk_test", isNetworkEnabled: network, isTrackingEnabled: false,
            store: MemStore(), transport: stub.transport,
            profile: profile, cdnBaseURL: URL(string: "https://cdn.example.test")!, i18nCacheTTL: ttl
        )
    }

    private func seeded(_ locale: String?, _ strings: [String: String], profile: String = "x:prod") -> ShipeasyClient {
        let c = client(StringsStub([:]), profile: profile, network: false)
        c.i18nStore!.seed(profile, I18nBlob(locale: locale, strings: strings))
        return c
    }

    // MARK: fetch

    func testLoadStringsFetchesWithClientKeyAndProfile() async {
        let stub = StringsStub(["ru:prod": ["locale": "ru", "strings": ["hello": "Привет, {{name}}"]]])
        let c = client(stub, profile: "ru:prod")
        let ok = await c.loadStrings()
        XCTAssertTrue(ok)
        let req = stub.stringsRequests.first
        XCTAssertEqual(req?.url?.host, "cdn.example.test")
        XCTAssertEqual(req?.url?.query, "profile=ru:prod")
        XCTAssertEqual(req?.value(forHTTPHeaderField: "X-SDK-Key"), "pk_test")
        XCTAssertEqual(req?.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(c.t("hello", ["name": "Аня"]), "Привет, Аня")
        XCTAssertEqual(c.locale(), "ru")
    }

    func testCachesPerProfileForTheTTL() async {
        let stub = StringsStub([
            "en:prod": ["locale": "en", "strings": ["k": "Hi"]],
            "de:prod": ["locale": "de", "strings": ["k": "Hallo"]],
        ])
        let c = client(stub, profile: "en:prod")
        await c.loadStrings()
        await c.loadStrings()
        XCTAssertEqual(stub.stringsRequests.count, 1, "a fresh copy is reused within the TTL")
        await c.loadStrings(profile: "de:prod")
        XCTAssertEqual(c.t("k"), "Hi")
        XCTAssertEqual(c.t("k", profile: "de:prod"), "Hallo")
        await c.loadStrings(force: true)
        XCTAssertEqual(stub.stringsRequests.count, 3)
    }

    func testFailedFetchReturnsFalseAndKeepsLastGoodCopy() async {
        let stub = StringsStub(["en:prod": ["strings": ["k": "Hi"]]])
        let c = client(stub, profile: "en:prod", ttl: 0)
        await c.loadStrings()
        stub.fail = true
        let ok = await c.loadStrings(force: true)
        XCTAssertTrue(ok, "the last good blob is still available")
        XCTAssertEqual(c.t("k"), "Hi")

        let fresh = client(stub, profile: "en:prod")
        let none = await fresh.loadStrings()
        XCTAssertFalse(none)
        XCTAssertEqual(fresh.t("k"), "k")
    }

    func testNonSuccessStatusIsAFailure() async {
        let stub = StringsStub(["en:prod": ["strings": ["k": "Hi"]]])
        stub.status = 403
        let c = client(stub, profile: "en:prod")
        let ok = await c.loadStrings()
        XCTAssertFalse(ok)
        XCTAssertEqual(c.t("k"), "k")
    }

    func testOfflineClientMakesNoRequest() async {
        let stub = StringsStub(["en:prod": ["strings": ["k": "Hi"]]])
        let c = client(stub, profile: "en:prod", network: false)
        let ok = await c.loadStrings()
        XCTAssertFalse(ok)
        XCTAssertEqual(c.t("k"), "k")
        XCTAssertTrue(stub.stringsRequests.isEmpty)
    }

    func testUnconfiguredProfileAsksForTheDefaultAlias() async {
        let stub = StringsStub(["default": ["locale": "fr", "strings": ["k": "Salut"]]])
        let c = client(stub)
        await c.loadStrings()
        XCTAssertEqual(stub.stringsRequests.first?.url?.query, "profile=default")
        XCTAssertEqual(c.t("k"), "Salut")
        XCTAssertEqual(c.locale(), "fr")
    }

    func testTMissTriggersOneBackgroundFetch() async throws {
        let stub = StringsStub(["en:prod": ["strings": ["k": "Hi"]]])
        let c = client(stub, profile: "en:prod")
        XCTAssertEqual(c.t("k"), "k", "returns the key before anything is loaded")
        _ = c.t("k")
        for _ in 0..<100 where c.t("k") == "k" {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(c.t("k"), "Hi")
        XCTAssertEqual(stub.stringsRequests.count, 1, "concurrent misses share one fetch")
    }

    // MARK: t()

    func testMissingKeyAndInterpolation() {
        let c = seeded(nil, ["cart.count": "{{count}} items", "hi": "Hi {{name}}, {{name}}"])
        XCTAssertEqual(c.t("cart.count", ["count": 3]), "3 items")
        XCTAssertEqual(c.t("hi", ["name": "Sam"]), "Hi Sam, Sam")
        XCTAssertEqual(c.t("missing.key"), "missing.key")
    }

    func testFallbackWhenKeyMissing() {
        let c = seeded("en", ["hi": "Hello {{name}}"])
        XCTAssertEqual(c.t("hi", fallback: "Hey {{name}}", ["name": "Sam"]), "Hello Sam", "a published value wins")
        XCTAssertEqual(c.t("missing", fallback: "Welcome, {{name}}", ["name": "Sam"]), "Welcome, Sam")
        XCTAssertEqual(c.t("missing", fallback: "Plain"), "Plain")
        XCTAssertEqual(c.t("missing"), "missing", "no fallback → the key")
    }

    func testFallbackWhenStringsNotLoaded() {
        // Offline client: nothing is (or will be) fetched.
        let c = client(StringsStub([:]), profile: "ru:prod", network: false)
        XCTAssertEqual(c.t("cta", fallback: "Buy now"), "Buy now")
        XCTAssertEqual(c.t("cta"), "cta")
        // Plural rules use the profile's language even with no blob.
        XCTAssertEqual(
            c.t("q", fallback: "{count, plural, one {# вопрос} few {# вопроса} many {# вопросов} other {# вопроса}}", ["count": 5]),
            "5 вопросов"
        )
    }

    func testFallbackWhenFetchFails() async {
        let stub = StringsStub([:])
        stub.fail = true
        let c = client(stub, profile: "en:prod")
        _ = await c.loadStrings()
        XCTAssertEqual(c.t("q.count", fallback: "{{count}} questions", ["count": 3]), "3 questions")
    }

    func testFallbackIsRenderedWithPluralBlocks() {
        let c = seeded("en", [:])
        let fb = "{count, plural, =0 {No questions} one {# question} other {# questions}}"
        XCTAssertEqual(c.t("q", fallback: fb, ["count": 0]), "No questions")
        XCTAssertEqual(c.t("q", fallback: fb, ["count": 1]), "1 question")
        XCTAssertEqual(c.t("q", fallback: fb, ["count": 7], profile: "x:prod"), "7 questions")
    }

    private let ru: [String: String] = [
        "q.count.one": "{{count}} вопрос",
        "q.count.few": "{{count}} вопроса",
        "q.count.many": "{{count}} вопросов",
        "q.count.other": "{{count}} вопроса",
    ]

    func testRussianOneFewMany() {
        let c = seeded("ru", ru)
        XCTAssertEqual(c.t("q.count", ["count": 1]), "1 вопрос")
        XCTAssertEqual(c.t("q.count", ["count": 3]), "3 вопроса")
        XCTAssertEqual(c.t("q.count", ["count": 5]), "5 вопросов")
        XCTAssertEqual(c.t("q.count", ["count": 11]), "11 вопросов")
        XCTAssertEqual(c.t("q.count", ["count": 21]), "21 вопрос")
        XCTAssertEqual(c.t("q.count", ["count": 1.5]), "1.5 вопроса")
    }

    func testLocaleFallsBackToProfileLanguage() {
        let c = seeded(nil, ru, profile: "ru:prod")
        XCTAssertEqual(c.locale(), "ru")
        XCTAssertEqual(c.t("q.count", ["count": 5]), "5 вопросов")
    }

    func testFallsBackToOtherThenBareKeyAndIgnoresNonNumericCount() {
        let c = seeded("en", ["a.other": "{{count}} things", "b": "{{count}} b"])
        XCTAssertEqual(c.t("a", ["count": 1]), "1 things")
        XCTAssertEqual(c.t("b", ["count": 2]), "2 b")
        XCTAssertEqual(c.t("b", ["count": "2"]), "2 b")
        XCTAssertEqual(c.t("b", ["count": true]), "true b", "a Bool is not a count")
    }

    func testICUPluralBlocks() {
        let c = seeded("ru", [
            "q": "У вас {count, plural, =0 {нет вопросов} one {# вопрос} few {# вопроса} many {# вопросов} other {# вопроса}}",
        ])
        XCTAssertEqual(c.t("q", ["count": 0]), "У вас нет вопросов")
        XCTAssertEqual(c.t("q", ["count": 2]), "У вас 2 вопроса")
        XCTAssertEqual(c.t("q", ["count": 25]), "У вас 25 вопросов")
    }

    func testMalformedBlocksAndMissingVariablesStayVerbatim() {
        XCTAssertEqual(I18nMessage.format("{n, plural, one {x}", ["n": 1], locale: "en"), "{n, plural, one {x}")
        XCTAssertEqual(I18nMessage.format("{n, plural, one {x} other {y}}", [:], locale: "en"), "{n, plural, one {x} other {y}}")
        XCTAssertEqual(
            I18nMessage.format("{n, plural, one {a {m, plural, one {# m} other {# ms}}} other {# n}}", ["n": 1, "m": 3], locale: "en"),
            "a 3 ms"
        )
        XCTAssertEqual(I18nMessage.format("{n, plural, =1 {one} other {#}}", ["n": 1.0], locale: "en"), "one")
    }

    func testICUSelectAndDateThroughT() {
        let c = seeded("de", [
            "reply": "{gender, select, female {Sie hat} male {Er hat} other {Sie haben}} geantwortet",
            "due": "Fällig am {d, date}",
        ], profile: "de:prod")
        XCTAssertEqual(c.t("reply", ["gender": "male"]), "Er hat geantwortet")
        XCTAssertEqual(c.t("reply", ["gender": "robot"]), "Sie haben geantwortet")
        let d = Date(timeIntervalSince1970: 1_772_712_000) // 2026-03-05T12:00:00Z
        XCTAssertEqual(c.t("due", ["d": d]), "Fällig am 5.3.2026")
        XCTAssertEqual(c.t("due", ["d": "2026-03-05T12:00:00Z"]), "Fällig am 5.3.2026")
        XCTAssertEqual(c.t("due", [:]), "Fällig am {d, date}", "a missing variable stays verbatim")
        // Fallbacks render through the same formatter.
        XCTAssertEqual(
            c.t("missing", fallback: "Platz {n, selectordinal, other {#.}} · {n, number}", ["n": 1200]),
            "Platz 1.200. · 1.200"
        )
        // Values are never parsed: braces inside a variable stay as-is.
        XCTAssertEqual(c.t("reply", ["gender": "{male}"]), "Sie haben geantwortet")
    }

    func testOtherLocaleFamilies() {
        XCTAssertEqual(Plurals.category("pl", 22), "few")
        XCTAssertEqual(Plurals.category("pl", 25), "many")
        XCTAssertEqual(Plurals.category("cs", 3), "few")
        XCTAssertEqual(Plurals.category("fr", 0), "one")
        XCTAssertEqual(Plurals.category("ar", 2), "two")
        XCTAssertEqual(Plurals.category("ja", 1), "other")
        XCTAssertEqual(Plurals.category("xx-unknown", 1), "one")
        XCTAssertEqual(Plurals.category("ru:prod", 5), "many")
    }

    func testLocaleFromProfile() {
        XCTAssertEqual(I18n.localeFromProfile("ru:prod"), "ru")
        XCTAssertEqual(I18n.localeFromProfile("pt-BR:staging"), "pt-BR")
        XCTAssertEqual(I18n.localeFromProfile("zh-Hant:prod"), "zh-Hant")
        XCTAssertNil(I18n.localeFromProfile("marketing"))
        XCTAssertNil(I18n.localeFromProfile("default"))
        XCTAssertNil(I18n.localeFromProfile(""))
        XCTAssertNil(I18n.localeFromProfile(nil))
        let c = client(StringsStub([:]), profile: "marketing", network: false)
        XCTAssertEqual(c.locale(), "en")
        XCTAssertEqual(c.locale(profile: "de:prod"), "de")
    }

    // MARK: formatters

    private let d = Date(timeIntervalSince1970: 1_796_990_400) // 2026-12-11T12:00:00Z
    private let utc = TimeZone(identifier: "UTC")!

    func testFormatIsBoundToTheProfileLocale() {
        let c = seeded("ru", [:])
        XCTAssertEqual(c.format().locale, "ru")
        XCTAssertEqual(c.format(profile: "en:prod").locale, "en")
    }

    func testDateAndTime() {
        let ru = I18nFormat(locale: "ru")
        let en = I18nFormat(locale: "en-US")
        XCTAssertEqual(en.date(d, timeZone: utc), "12/11/26")
        XCTAssertEqual(ru.date(d, timeZone: utc), "11.12.2026")
        XCTAssertTrue(ru.date(d, style: .long, timeZone: utc).contains("декабря"))
        XCTAssertEqual(ru.time(d, timeZone: utc), "12:00")
        XCTAssertTrue(en.time(d, timeZone: utc).hasPrefix("12:00"))
        XCTAssertEqual(en.date("2026-12-11T12:00:00Z", timeZone: utc), "12/11/26")
        XCTAssertEqual(en.date("2026-12-11T12:00:00.250Z", timeZone: utc), "12/11/26")
    }

    func testNumberCurrencyList() {
        let ru = I18nFormat(locale: "ru")
        let en = I18nFormat(locale: "en-US")
        XCTAssertEqual(en.number(1234567.5), "1,234,567.5")
        XCTAssertEqual(ru.number(1234567.5).filter { !$0.isWhitespace }, "1234567,5")
        XCTAssertEqual(en.number(42), "42")
        XCTAssertEqual(en.number(1.23456, maximumFractionDigits: 2), "1.23")
        XCTAssertEqual(en.currency(10, code: "EUR"), "€10.00")
        XCTAssertTrue(ru.currency(10, code: "EUR").contains("€"))
        XCTAssertTrue(ru.currency(10, code: "EUR").hasPrefix("10,00"))
        XCTAssertEqual(en.list(["a", "b", "c"]), "a, b, and c")
        XCTAssertEqual(en.list(["a", "b"], type: .or), "a or b")
        #if canImport(Darwin)
        XCTAssertEqual(ru.list(["портале пациента", "email"]), "портале пациента и email")
        XCTAssertEqual(ru.list(["a", "b"], type: .or), "a или b")
        #endif
        XCTAssertEqual(en.list([]), "")
        XCTAssertEqual(en.list(["solo"]), "solo")
    }

    func testRelative() {
        let en = I18nFormat(locale: "en")
        let now = d
        XCTAssertEqual(en.relative(-1, unit: .day), "yesterday")
        XCTAssertEqual(en.relative(-1, unit: .day, numeric: .always), "1 day ago")
        XCTAssertEqual(en.relative(now.addingTimeInterval(-3 * 86_400), now: now), "3 days ago")
        XCTAssertEqual(en.relative(now.addingTimeInterval(2 * 3_600), now: now), "in 2 hours")
        XCTAssertEqual(en.relative(now.addingTimeInterval(-31 * 86_400), now: now), "last month")
        XCTAssertEqual(en.relative(now, now: now), "now")
        #if canImport(Darwin)
        let ru = I18nFormat(locale: "ru")
        XCTAssertEqual(ru.relative(now.addingTimeInterval(-31 * 86_400), now: now), "в прошлом месяце")
        XCTAssertEqual(ru.relative(now.addingTimeInterval(-3 * 86_400), now: now), "3 дня назад")
        XCTAssertEqual(ru.relative(now.addingTimeInterval(2 * 3_600), now: now), "через 2 часа")
        XCTAssertEqual(ru.relative(now, now: now), "сейчас")
        XCTAssertEqual(ru.relative(-1, unit: .day), "вчера")
        XCTAssertEqual(ru.relative(-1, unit: .day, numeric: .always), "1 день назад")
        XCTAssertEqual(en.relative(-2, unit: .week, numeric: .always), "2 weeks ago")
        #endif
    }

    func testEnglishFallbacks() {
        XCTAssertEqual(I18nFormat.englishList(["a", "b", "c"], type: .and), "a, b, and c")
        XCTAssertEqual(I18nFormat.englishList(["a", "b"], type: .or), "a or b")
        XCTAssertEqual(I18nFormat.englishRelative(-1, unit: .day, numeric: .auto), "yesterday")
        XCTAssertEqual(I18nFormat.englishRelative(-1, unit: .day, numeric: .always), "1 day ago")
        XCTAssertEqual(I18nFormat.englishRelative(2, unit: .hour, numeric: .auto), "in 2 hours")
        XCTAssertEqual(I18nFormat.englishRelative(0, unit: .second, numeric: .auto), "now")
        XCTAssertEqual(I18nFormat.englishRelative(-1, unit: .month, numeric: .auto), "last month")
    }

    func testFormattersNeverThrowOnBadInput() {
        let en = I18nFormat(locale: "en")
        XCTAssertEqual(en.date("not a date"), "Invalid Date")
        XCTAssertEqual(en.relative("not a date"), "Invalid Date")
        XCTAssertEqual(en.relative(.nan, unit: .day), "Invalid Date")
        XCTAssertEqual(en.date(Date(timeIntervalSince1970: .infinity)), "Invalid Date")
        XCTAssertEqual(en.currency(10, code: "nope!"), "10 nope!")
        let bad = I18nFormat(locale: "not_a_locale!")
        XCTAssertFalse(bad.number(1).isEmpty)
        XCTAssertFalse(bad.date(d).isEmpty)
        XCTAssertFalse(bad.list(["a", "b"]).isEmpty)
        XCTAssertFalse(bad.relative(-1, unit: .day).isEmpty)
    }
}
