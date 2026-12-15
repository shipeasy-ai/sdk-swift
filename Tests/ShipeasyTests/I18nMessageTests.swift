import XCTest
@testable import Shipeasy
@testable import ShipeasyI18n

/// The ICU message subset behind `t()` (I18nMessage.swift). The golden vectors
/// are the cross-renderer contract shared with sdk-ts, the CDN loader and every
/// server SDK — vendored byte-for-byte from the shipeasy monorepo
/// (packages/core/src/i18n/__fixtures__/message-vectors.json). Never edit the
/// copy; a case that fails here is a bug in the formatter.
final class I18nMessageTests: XCTestCase {

    private struct Vector {
        let name: String
        let locale: String
        let message: String
        let vars: [String: Any]
        let expected: String
    }

    /// Decoded with JSONSerialization on purpose: numbers arrive as NSNumber and
    /// `null` as NSNull — what an app passing decoded JSON straight into `t()`
    /// hands the formatter.
    private func vectors() throws -> [Vector] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "i18n-message-vectors", withExtension: "json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let cases = try XCTUnwrap(root["cases"] as? [[String: Any]])
        return try cases.map { c in
            Vector(
                name: try XCTUnwrap(c["name"] as? String),
                locale: try XCTUnwrap(c["locale"] as? String),
                message: try XCTUnwrap(c["message"] as? String),
                vars: try XCTUnwrap(c["vars"] as? [String: Any]),
                expected: try XCTUnwrap(c["expected"] as? String)
            )
        }
    }

    func testGoldenVectors() throws {
        let all = try vectors()
        XCTAssertEqual(all.count, 64)
        for v in all {
            XCTAssertEqual(I18nMessage.format(v.message, v.vars, locale: v.locale), v.expected, v.name)
        }
    }

    // MARK: Swift-native values (the vectors arrive as NSNumber / NSNull)

    func testSwiftNativeValues() {
        let f = { (m: String, vars: [String: Any]) in I18nMessage.format(m, vars, locale: "en") }
        XCTAssertEqual(f("{n}", ["n": 3.0]), "3", "a whole Double prints like JS String()")
        XCTAssertEqual(f("{n}", ["n": 1.5]), "1.5")
        XCTAssertEqual(f("{b}", ["b": true]), "true")
        XCTAssertEqual(f("{n, plural, one {# file} other {# files}}", ["n": 1]), "1 file")
        XCTAssertEqual(f("{b, plural, one {x} other {y}}", ["b": true]), "{b, plural, one {x} other {y}}",
                       "a Bool is not a number")
        let none: String? = nil
        XCTAssertEqual(f("Hi {name}", ["name": none as Any]), "Hi {name}", "Optional.none is missing")
        XCTAssertEqual(f("Hi {name}", ["name": Optional("Ann") as Any]), "Hi Ann")
        XCTAssertEqual(f("{n, number, integer}", ["n": 2.5]), "3", "ties round away from zero, like Intl")
    }

    func testDatesFromDateAndEpochMillis() {
        let d = Date(timeIntervalSince1970: 1_772_712_000) // 2026-03-05T12:00:00Z
        XCTAssertEqual(I18nMessage.format("{d, date}", ["d": d], locale: "de"), "5.3.2026")
        XCTAssertEqual(I18nMessage.format("{d, date}", ["d": 1_772_712_000_000], locale: "en"), "3/5/2026")
        XCTAssertEqual(I18nMessage.format("{d, date, short}", ["d": d], locale: "en"), "3/5/26")
        XCTAssertTrue(I18nMessage.format("{d, date, long}", ["d": d], locale: "en").contains("March"))
        XCTAssertFalse(I18nMessage.format("{d, time}", ["d": d], locale: "en").contains("{"))
        XCTAssertEqual(I18nMessage.format("{d, date}", ["d": [1]], locale: "en"), "{d, date}")
    }

    func testOrdinalTable() {
        XCTAssertEqual(Plurals.ordinalCategory("en", 1), "one")
        XCTAssertEqual(Plurals.ordinalCategory("en", 2), "two")
        XCTAssertEqual(Plurals.ordinalCategory("en", 23), "few")
        XCTAssertEqual(Plurals.ordinalCategory("en", 13), "other")
        XCTAssertEqual(Plurals.ordinalCategory("en", 1.5), "other")
        XCTAssertEqual(Plurals.ordinalCategory("sv", 2), "one")
        XCTAssertEqual(Plurals.ordinalCategory("sv", 12), "other")
        XCTAssertEqual(Plurals.ordinalCategory("it", 8), "many")
        XCTAssertEqual(Plurals.ordinalCategory("ca", 4), "few")
        XCTAssertEqual(Plurals.ordinalCategory("hu", 5), "one")
        XCTAssertEqual(Plurals.ordinalCategory("uk", 23), "few")
        XCTAssertEqual(Plurals.ordinalCategory("be", 22), "few")
        XCTAssertEqual(Plurals.ordinalCategory("fr", 1), "one")
        XCTAssertEqual(Plurals.ordinalCategory("ru", 1), "other")
        XCTAssertEqual(Plurals.ordinalCategory("ja", 1), "other")
        XCTAssertEqual(Plurals.ordinalCategory("xx", 2), "two", "unknown locales use English")
        // Every language with a cardinal rule has an ordinal rule too.
        XCTAssertEqual(Set(Plurals.rules.keys).subtracting(Plurals.ordinalRules.keys), [])
    }
}
