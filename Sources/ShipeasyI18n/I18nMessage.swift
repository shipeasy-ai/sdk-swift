import Foundation

// MARK: - i18n message formatting (the ICU subset behind `t()`)
//
// Port of sdk-ts `src/client/i18n-message.ts` — the ICU MessageFormat subset
// every Shipeasy renderer implements identically (sdk-ts `i18n.t`, the CDN
// loader's `window.i18n.t`, every server SDK). The cross-renderer contract is
// the golden vectors in `Tests/ShipeasyTests/Fixtures/i18n-message-vectors.json`
// (vendored byte-for-byte from the shipeasy monorepo's
// packages/core/src/i18n/__fixtures__/message-vectors.json — never edit the copy).
//
//   {{name}}                         legacy interpolation (String(value))
//   {name}                           ICU simple argument (String(value))
//   {n, number}                      locale number; styles: integer, percent
//   {d, date} / {d, time}            locale date / time of day; styles:
//                                    short, medium, long, full
//   {n, plural, [offset:k] =0 {…} one {…} other {…}}
//   {n, selectordinal, one {#st} two {#nd} few {#rd} other {#th}}
//   {g, select, female {…} male {…} other {…}}
//   #                                inside a plural/selectordinal branch: the
//                                    number (minus offset), locale-formatted
//
// Branch bodies are messages themselves, so blocks nest. Variable VALUES are
// never parsed — a value containing braces renders as-is.
//
// Never throws. An argument whose variable is missing (absent, nil or NSNull),
// whose value can't be formatted, or whose block doesn't parse (unbalanced
// braces, unknown type, no matching branch and no `other`) renders as its own
// source text, verbatim. Braces that don't open an argument (`{"a":1}`, a lone
// `{`) are literal text. There is no apostrophe quoting.
//
// "String(value)" means JavaScript's String(): whole numbers print without a
// trailing `.0` (`3.0` → "3"), so a value renders the same here as on the web.
//
// The text is walked as Unicode scalars, not Characters: a combining mark after
// a `{` must not fuse with it into one grapheme and hide the brace.
enum I18nMessage {
    typealias Scalars = [Unicode.Scalar]

    /// `ru:prod` → `ru`; a missing or malformed tag → `en`.
    static func messageLocale(_ locale: String?) -> String {
        I18n.localeFromProfile(locale) ?? "en"
    }

    /// Format one message: interpolate `{{name}}` / `{name}` and expand ICU
    /// number/date/time/plural/selectordinal/select arguments for `locale`
    /// (a BCP 47 tag or a `<locale>:<env>` profile name).
    static func format(_ message: String, _ variables: [String: Any], locale: String?) -> String {
        guard message.contains("{") else { return message }
        let loc = messageLocale(locale)
        let ctx = Ctx(vars: variables, locale: loc, fmt: I18nFormat(locale: loc))
        return render(Array(message.unicodeScalars), ctx, pound: nil)
    }

    private struct Ctx {
        let vars: [String: Any]
        let locale: String
        let fmt: I18nFormat

        /// The variable's value, or nil when absent / nil / NSNull.
        func value(_ name: String) -> Any? { I18nMessage.unwrap(vars[name]) }
    }

    // MARK: rendering

    private static func render(_ s: Scalars, _ ctx: Ctx, pound: String?) -> String {
        var out = String.UnicodeScalarView()
        var i = 0
        while i < s.count {
            let ch = s[i]
            if ch == "#", let pound {
                out.append(contentsOf: pound.unicodeScalars)
                i += 1
                continue
            }
            if ch != "{" {
                out.append(ch)
                i += 1
                continue
            }
            if let (name, end) = legacyArg(s, i) {
                if let v = ctx.value(name) {
                    out.append(contentsOf: jsString(v).unicodeScalars)
                } else {
                    out.append(contentsOf: s[i..<end])
                }
                i = end
                continue
            }
            if let end = readBraced(s, i),
               let rendered = renderArg(Array(s[(i + 1)..<(end - 1)]), source: s[i..<end], ctx, pound: pound) {
                out.append(contentsOf: rendered.unicodeScalars)
                i = end
            } else {
                out.append("{")
                i += 1
            }
        }
        return String(out)
    }

    /// One `{…}` block. nil = not an argument at all (the caller treats the `{`
    /// as text); otherwise the rendering, or the source when it can't render.
    private static func renderArg(_ body: Scalars, source: ArraySlice<Unicode.Scalar>, _ ctx: Ctx, pound: String?) -> String? {
        guard let head = parseHead(body) else { return nil }
        let src = String(String.UnicodeScalarView(source))
        guard let v = ctx.value(head.name) else { return src }
        let style = jsTrim(head.rest.map { String(String.UnicodeScalarView($0)) } ?? "")
        switch head.type {
        case nil:
            return jsString(v)
        case "number":
            guard let n = toNumber(v) else { return src }
            switch style {
            case "integer": return ctx.fmt.number(n, maximumFractionDigits: 0)
            case "percent": return ctx.fmt.percent(n)
            default: return ctx.fmt.number(n)
            }
        case "date", "time":
            guard let d = toDate(v) else { return src }
            let s = dateStyles[style]
            if head.type == "date" {
                return s.map { ctx.fmt.date(d, style: $0) } ?? ctx.fmt.defaultDate(d)
            }
            return s.map { ctx.fmt.time(d, style: $0) } ?? ctx.fmt.defaultTime(d)
        case "plural", "selectordinal":
            let cardinal = head.type == "plural"
            guard let n = toNumber(v), let rest = head.rest,
                  let parsed = parseBranches(rest, allowOffset: cardinal)
            else { return src }
            let shown = n - parsed.offset
            let category = cardinal
                ? Plurals.category(ctx.locale, shown)
                : Plurals.ordinalCategory(ctx.locale, shown)
            guard let chosen = parsed.branches["=\(jsNumberString(n))"]
                ?? parsed.branches[category]
                ?? parsed.branches["other"]
            else { return src }
            return render(chosen, ctx, pound: ctx.fmt.number(shown))
        case "select":
            guard let rest = head.rest, let parsed = parseBranches(rest, allowOffset: false),
                  let chosen = parsed.branches[jsString(v)] ?? parsed.branches["other"]
            else { return src }
            return render(chosen, ctx, pound: pound)
        default:
            return src
        }
    }

    private static let dateStyles: [String: DateFormatter.Style] = [
        "short": .short, "medium": .medium, "long": .long, "full": .full,
    ]

    // MARK: parsing

    /// Index just past the `}` closing the `{` at `open`, or nil if unbalanced.
    private static func readBraced(_ s: Scalars, _ open: Int) -> Int? {
        var depth = 0
        var i = open
        while i < s.count {
            if s[i] == "{" { depth += 1 }
            else if s[i] == "}" {
                depth -= 1
                if depth == 0 { return i + 1 }
            }
            i += 1
        }
        return nil
    }

    /// `{{name}}` at `i`: the name and the index just past it.
    private static func legacyArg(_ s: Scalars, _ i: Int) -> (String, Int)? {
        guard i + 1 < s.count, s[i] == "{", s[i + 1] == "{" else { return nil }
        var j = i + 2
        while j < s.count, isWord(s[j]) { j += 1 }
        guard j > i + 2, j + 1 < s.count, s[j] == "}", s[j + 1] == "}" else { return nil }
        return (String(String.UnicodeScalarView(s[(i + 2)..<j])), j + 2)
    }

    /// The head of an argument — `name`, optionally `, type`, optionally `, rest`
    /// (sdk-ts `ARG_HEAD`: `^\s*(\w+)\s*(?:,\s*(\w+)\s*(?:,([\s\S]*))?)?$`).
    private static func parseHead(_ b: Scalars) -> (name: String, type: String?, rest: Scalars?)? {
        var i = 0
        func skipSpace() { while i < b.count, isSpace(b[i]) { i += 1 } }
        func word() -> String? {
            let start = i
            while i < b.count, isWord(b[i]) { i += 1 }
            return i > start ? String(String.UnicodeScalarView(b[start..<i])) : nil
        }
        skipSpace()
        guard let name = word() else { return nil }
        skipSpace()
        if i == b.count { return (name, nil, nil) }
        guard b[i] == "," else { return nil }
        i += 1
        skipSpace()
        guard let type = word() else { return nil }
        skipSpace()
        if i == b.count { return (name, type, nil) }
        guard b[i] == "," else { return nil }
        return (name, type, Array(b[(i + 1)...]))
    }

    /// `selector {body}` pairs of a plural/select block (first selector wins on
    /// a duplicate), plus a plural's `offset:k`; nil if malformed or empty.
    private static func parseBranches(_ spec: Scalars, allowOffset: Bool) -> (branches: [String: Scalars], offset: Double)? {
        var branches: [String: Scalars] = [:]
        var offset = 0.0
        var i = 0
        while i < spec.count {
            while i < spec.count, isSpace(spec[i]) { i += 1 }
            if i >= spec.count { break }
            let selStart = i
            while i < spec.count, spec[i] != "{", !isSpace(spec[i]) { i += 1 }
            let selector = String(String.UnicodeScalarView(spec[selStart..<i]))
            if allowOffset, branches.isEmpty, selector.hasPrefix("offset:") {
                guard let k = jsNumber(String(selector.dropFirst(7))) else { return nil }
                offset = k
                continue
            }
            while i < spec.count, isSpace(spec[i]) { i += 1 }
            guard !selector.isEmpty, i < spec.count, spec[i] == "{", let close = readBraced(spec, i) else {
                return nil
            }
            if branches[selector] == nil { branches[selector] = Array(spec[(i + 1)..<(close - 1)]) }
            i = close
        }
        return branches.isEmpty ? nil : (branches, offset)
    }

    /// JavaScript `\w`: ASCII letters, digits and `_`.
    private static func isWord(_ c: Unicode.Scalar) -> Bool {
        switch c.value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x5F: return true
        default: return false
        }
    }

    /// JavaScript `\s` (WhiteSpace + LineTerminator), exactly — Swift's
    /// `isWhitespace` differs on U+0085 and U+FEFF.
    static func isSpace(_ c: Unicode.Scalar) -> Bool {
        switch c.value {
        case 0x09...0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF:
            return true
        default:
            return false
        }
    }

    private static func jsTrim(_ s: String) -> String {
        let u = Array(s.unicodeScalars)
        var lo = 0, hi = u.count
        while lo < hi, isSpace(u[lo]) { lo += 1 }
        while hi > lo, isSpace(u[hi - 1]) { hi -= 1 }
        return String(String.UnicodeScalarView(u[lo..<hi]))
    }

    // MARK: values

    /// nil for an absent value, `Optional.none` boxed in `Any`, or NSNull;
    /// otherwise the value with any Optional wrapping removed.
    static func unwrap(_ v: Any?) -> Any? {
        guard let v else { return nil }
        if v is NSNull { return nil }
        let m = Mirror(reflecting: v)
        if m.displayStyle == .optional {
            guard let inner = m.children.first?.value else { return nil }
            return unwrap(inner)
        }
        return v
    }

    /// JavaScript's `Number(string)` for the forms a message or a variable
    /// carries: whitespace-trimmed, empty → 0, non-finite → nil.
    private static func jsNumber(_ s: String) -> Double? {
        let t = jsTrim(s)
        if t.isEmpty { return 0 }
        guard let d = Double(t), d.isFinite else { return nil }
        return d
    }

    /// A finite number from a numeric variable or a numeric string (`"2500"`).
    private static func toNumber(_ v: Any) -> Double? {
        if let d = Plurals.number(v) { return d }
        if let s = v as? String, !jsTrim(s).isEmpty { return jsNumber(s) }
        return nil
    }

    /// A `Date`, epoch milliseconds, or an ISO 8601 string.
    private static func toDate(_ v: Any) -> Date? {
        if let d = v as? Date { return d.timeIntervalSince1970.isFinite ? d : nil }
        if let ms = Plurals.number(v) {
            // JavaScript's Date range: ±8.64e15 ms around the epoch.
            return abs(ms) <= 8.64e15 ? Date(timeIntervalSince1970: ms / 1000) : nil
        }
        if let s = v as? String { return I18nFormat.parseISO(s) }
        return nil
    }

    /// JavaScript `String(value)`.
    static func jsString(_ v: Any) -> String {
        if let s = v as? String { return s }
        if Plurals.isBool(v) { return (v as? Bool) == true ? "true" : "false" }
        if let d = Plurals.number(v, allowNonFinite: true) { return jsNumberString(d) }
        return "\(v)"
    }

    /// JavaScript `String(number)` for the cases that matter here: whole
    /// numbers without a trailing `.0`, `NaN` / `Infinity` spelled as JS does.
    static func jsNumberString(_ d: Double) -> String {
        if d.isNaN { return "NaN" }
        if d.isInfinite { return d < 0 ? "-Infinity" : "Infinity" }
        if d == d.rounded(.towardZero), abs(d) < 9e15 { return String(Int64(d)) }
        return "\(d)"
    }
}
