# Changelog

## 3.4.0 — 2026-12-15

### Added: modular SDK — link only the modules you use

The client SDK is now a core plus five feature modules, each its own SwiftPM
library product. Depend on `ShipeasyCore` and the modules you call, and list
them in the one configure call:

```swift
import ShipeasyCore
import ShipeasyFlags
import ShipeasyErrors

configureClient(clientKey: "pk_live_…", modules: [FlagsModule(), ErrorsModule()])
```

| Product | Pass | Covers |
| --- | --- | --- |
| `ShipeasyFlags` | `FlagsModule()` | `getFlag`, `getConfig`, `getKillswitch`, `overrideFlag` / `overrideConfig` |
| `ShipeasyExperiments` | `ExperimentsModule()` | `universe(_:).assign()`, exposures, sticky bucketing, `overrideExperiment` |
| `ShipeasyEvents` | `EventsModule()` | `track(_:properties:)` |
| `ShipeasyErrors` | `ErrorsModule()` | `see()` / `seeViolation()` / `controlFlowException()`, `correlate(_:)` |
| `ShipeasyI18n` | `I18nModule(profile:cdnBaseURL:cacheTTL:)` | `loadStrings`, `t`, `locale`, `format` |

- `ShipeasyCore` holds only shared infrastructure (key, URLs, env, network
  gate, logging, telemetry, the SDK's own error reporting, identity and the
  persisted anon id, `/collect`, the `ShipeasyClient` actor, the module
  registry) and depends on no module. Each module depends on core only; flags
  and experiments share one internal `/sdk/evaluate` state, so listing both is
  still one request. CI checks the target graph and builds with
  `--explicit-target-dependency-import-check error`; a test target linked
  against core + flags only proves a flags-only app builds.
- Only listed modules hit the network: without flags or experiments nothing
  calls `/sdk/evaluate`; without i18n nothing fetches strings.
- A module that is linked but not listed never breaks a read: the API logs one
  warning per module and API and returns the not-ready default. The
  `overrideFlag` / `overrideConfig` / `overrideExperiment` test helpers fail
  loudly instead (error log + `assertionFailure`). A module that is not linked
  has no API at all — a compile error.
- `ShipeasyClient.hasModule(_:)` reports what a client runs.
- There is no bug-reports module: the Swift SDK has no public intake to expose.

`Shipeasy` stays the full barrel: it re-exports every module, and its
`configureClient(clientKey:)` / `ShipeasyClient(clientKey:)` without
`modules:` register all of them, with `profile:` / `cdnBaseURL:` /
`i18nCacheTTL:` mapped onto `I18nModule`. Existing integrations are unchanged.

Sources moved from `Sources/Shipeasy/` into per-module targets
(`Sources/ShipeasyCore`, `ShipeasyFlags`, …); `SDK_VERSION` now lives in
`Sources/ShipeasyCore/Version.swift`.

## 3.3.0 — 2026-12-13

### Added: ICU select, selectordinal, number and date in `t()` (sdk-ts 9.8.0 parity)

`t()` rendered `{{name}}` and ICU `plural` blocks only, so copy migrated from
react-intl, FormatJS or Lingui showed raw `{gender, select, …}` text. Values and
fallbacks now render the ICU subset every Shipeasy renderer shares: `{name}`,
`{n, number[, integer|percent]}`, `{d, date|time[, short|medium|long|full]}` (a
`Date`, epoch milliseconds or an ISO 8601 string), `plural` (now with
`offset:k`), `selectordinal` (a CLDR ordinal table next to the cardinal one) and
`select`, nested to any depth. One formatter (`Sources/Shipeasy/I18nMessage.swift`)
replaces the old plural-block expansion; suffix plural keys are unchanged.

Pinned to the cross-SDK golden vectors
(`Tests/ShipeasyTests/Fixtures/i18n-message-vectors.json`, vendored byte-for-byte
from the shipeasy monorepo) — all 64 pass.

Behaviour changes, all toward the shared contract:

- `#` is formatted in the locale (`1,200`, `1.200`), not printed raw (`1200`).
- `{{name}}` names are `\w+` (letters, digits, `_`); `{{user.name}}` and
  `{{ name }}` are no longer substituted. A `nil` / `NSNull` variable leaves the
  placeholder verbatim instead of printing `nil`.
- Variable values are inserted as-is and never parsed: a value containing
  `{other}` used to be expanded by the plural pass.
- A whole `Double` interpolates without `.0` (`3.0` → `3`), like `String()` in
  JavaScript.
- An `NSNumber` boolean from `JSONSerialization` is no longer a number, and an
  `NSNumber` `1` from JSON is no longer mistaken for a boolean.
- `I18nFormat` number formatting rounds ties away from zero (`Intl`'s
  `halfExpand`) instead of Foundation's banker's rounding.

## 3.2.0 — 2026-12-12

### Added: i18n in the native client (shipeasy ops #743 / #744 / #740 parity)

The Swift SDK now renders dashboard-published strings, matching sdk-ruby 4.9.1
and sdk-ts 9.7.0. It rides the one `configureClient(...)` call and the public
client key — there is no separate i18n init.

- `configureClient(..., profile: String? = nil, cdnBaseURL: URL = https://cdn.shipeasy.ai, i18nCacheTTL: TimeInterval = 60)`
  (same three parameters on `ShipeasyClient.init`). `profile` names the default
  profile (`"ru:prod"`); `nil` reads the project's default profile. When set,
  its strings are fetched at launch.
- `ShipeasyClient.loadStrings(profile: String? = nil, force: Bool = false) async -> Bool`
  fetches `GET {cdnBaseURL}/sdk/i18n/strings?profile=…` with `X-SDK-Key`, cached
  per profile for `i18nCacheTTL` seconds. A failure logs at warn, keeps the last
  good copy, and never throws.
- `ShipeasyClient.t(_ key: String, fallback: String? = nil, _ variables: [String: Any] = [:], profile: String? = nil) -> String`
  is synchronous (`nonisolated`), so it works in a SwiftUI `body`. Same contract
  as sdk-ts `i18n.t(key, fallback, vars)` and sdk-ruby `Shipeasy::I18n.t`: a
  missing key, or strings not loaded / unfetchable, returns `fallback` rendered
  with the same interpolation and plural rules; with no fallback, the key. A miss
  or an expired copy starts one background fetch. `{{var}}` interpolation; a numeric `count` picks
  `key.<zero|one|two|few|many|other>` by the CLDR cardinal rule, then
  `key.other`, then `key` (the plural table is ported from sdk-ruby, not
  `.stringsdict`, so every SDK picks the same form; unknown locales use the
  English rule); ICU `{count, plural, =0 {…} one {# …} other {# …}}` blocks are
  expanded, `=N` beating the category, nested blocks included.
- `ShipeasyClient.locale(profile: String? = nil) -> String` — the blob's
  `locale`, else the profile's language (`ru` for `ru:prod`), else `en`.
- `ShipeasyClient.format(profile: String? = nil) -> I18nFormat`, and the public
  `I18nFormat(locale:)`: `date` (short numeric by default; `Date` or ISO 8601
  string), `time` (hour + minute), `number`, `currency(_:code:)`,
  `list(_:type:)` (`I18nListType.and` / `.or`), and `relative` (an amount +
  `I18nRelativeUnit`, or a `Date` against `now`; `I18nRelativeNumeric.auto`
  names "yesterday"). Foundation formatters only; nothing throws — a bad date
  renders "Invalid Date". On Linux, `list` and `relative` render in English.

Item 5 of the parity spec — the HTML tag helpers (`inline_data`, `script_tag`,
`head_tags`) — does not apply: they exist for server-rendered pages, and a
native app has no `<head>`.

## 3.1.0 — 2026-11-19

### Added: link an app error to the server exception behind it

Ingest joins an app error report and a server error report that share a
`correlation_id`, and records the server exception as the app error's cause. The
server SDKs read the token from the `X-SE-Correlation` request header; until now
the Swift client had no way to send it, so an iOS app's errors never linked to
the backend exception behind them.

- `correlate(_ request: URLRequest) -> (request: URLRequest, correlationId: String)`
  returns a copy of the request with a fresh `X-SE-Correlation` UUID header, plus
  that token.
- `SeeChain.correlated(with:)` puts the token on the report, which then carries
  `correlation_id`. A nil or malformed token (not `^[A-Za-z0-9-]{8,64}$`) is
  dropped; `correlation_id` is omitted unless a valid token was set.

Explicit by design: the SDK does not swizzle `URLSession`. Correlate only the
requests you make to your own backend.

## 3.0.0 — 2026-07-27

### BREAKING: `ShipeasyAdmin` drops the i18n `chunk` concept

Publishing is profile-wide — the whole profile is snapshotted into one KV blob —
so `chunk` never scoped what actually shipped. The admin client is regenerated
against the spec that removes it: `chunkId` is gone from key rows, `chunk` is
gone from the push request, and `publishI18nProfile` loses its chunk-only typed
body.

This is a breaking change to the **`ShipeasyAdmin` library product only**. The
`Shipeasy` product — `configureClient`, `ShipeasyClient`, flag/config/killswitch
reads, `universe(_:).assign()`, `track`, and `see()` — is untouched. If you only
`import Shipeasy`, nothing changes for you.

### Fixed: `ShipeasyAdmin` did not compile

Removing the `chunk` field from `PushI18nKeysResponse` left a trailing comma in
its generated `init(...)` parameter list, so the whole `ShipeasyAdmin` target
failed to parse (`unexpected ',' separator`). Every CI run since that change has
been red, and 2.3.0 was the last version that built from a clean checkout.

### Docs: where `see()` extras go in the chain

`causesThe(subject)` and `to(outcome)` are two halves of one sentence, so the
docs no longer teach `causesThe(x).extras([...]).to(y)` — wedging the debug
payload between the subject and the outcome splits the consequence in half and
is hard to read. That shape is now a documented hard ban.

`to(_:)` returns `Void`, so extras cannot trail the terminal in Swift: pass them
inline as `to(_:extras:)`. Docs, snippet and the bundled skill updated to match.

## 2.3.0 — 2026-07-13

### Added — inline extras on `see(...).to(_:extras:)`

- **Added** `SeeChain.to(_:extras:)` — the terminal now takes the extras inline,
  e.g. `see(error).causesThe("checkout").to("use cached prices", extras: ["order_id": oid])`.
  Equivalent to a final `.extras(...)`; it folds under any earlier `.extras`
  (later wins on a shared key), so there is no longer an order to remember. The
  merge happens synchronously on the calling side before the actor hop, exactly
  like `.extras(...)`. The plain `to("outcome")` form is unchanged (the new
  parameter defaults to `nil`).

## 2.2.0 — 2026-07-11

### Added — local overrides on `ShipeasyClient`

Force a flag, config, or experiment to a value at runtime, winning over the cached
`/sdk/evaluate` assignments. Primarily for tests and the native devtools overlay,
which drives them live over the React Native bridge so a forced variant takes
effect without a reload. All are `async` (the client is an `actor`):

- **Added** `ShipeasyClient.overrideFlag(_:_:)` — force `getFlag(name)` to a Bool.
- **Added** `ShipeasyClient.overrideConfig(_:_:)` — force `getConfig(name)` to a
  value; passing `nil` forces "absent" (the caller's default).
- **Added** `ShipeasyClient.overrideExperiment(_:group:params:)` — force
  `universe(u).assign()` to enrol the unit in `group`, with `params` layered over
  the universe defaults. No exposure is logged.
- **Added** `ShipeasyClient.removeOverride(kind:name:)`, `clearOverrides()`, and
  `overridesSnapshot()` (the store, shaped for the devtools overlay).

Overrides win over the cached assignment and skip telemetry/exposure — an explicit
in-code (or devtools) decision. The experiment override requires the experiment to
be known to the client (present in the cached assignments) so its owning universe
is resolvable, matching the precedence in the other Shipeasy SDKs.

## 2.1.0 — 2026-07-08

### Added — environment-derived network & telemetry (egress) defaults

The client is now **quiet by default outside production**: on a dev machine or in
CI it makes **no** outbound request (no `/sdk/evaluate`, no `/collect`, no usage
telemetry) unless it detects a production environment or you opt in explicitly.

- **Added** `ShipeasyClient.init(..., isNetworkEnabled: Bool? = nil, isTrackingEnabled: Bool? = nil, ...)`
  and the matching `configureClient(..., isNetworkEnabled:isTrackingEnabled:...)`
  options.
  - `isNetworkEnabled` is the **master egress switch** — when off, the client is
    fully offline (reads serve the cache / supplied defaults; `track`, exposures
    and `see()` become no-ops).
  - `isTrackingEnabled` toggles the per-evaluation usage telemetry beacon; it is
    forced off whenever the network switch is off.
  - Both default to **on in production and off in every other environment**.
    Passing an explicit `true`/`false` always overrides the environment default.
- **Added** the internal `isProductionEnv(_:)` helper. It decides "production" from
  the native env var `SHIPEASY_ENV`, then `APP_ENV`, then `ENV`
  (`production`/`prod`, case-insensitive ⇒ prod); with no native var set it falls
  back to the `#if DEBUG` build flag (debug ⇒ not prod, release ⇒ prod), then to
  the SDK's own `env:` option (default `"prod"`).

**BEHAVIOUR CHANGE:** earlier versions always made network calls regardless of
environment. To restore that everywhere, set `SHIPEASY_ENV=production` in the
app's environment, ship a release build, or pass `isNetworkEnabled: true`.

**Note:** the `disableTelemetry` init/`configureClient` parameter is replaced by
`isTrackingEnabled` (its inverse). Replace `disableTelemetry: true` with
`isTrackingEnabled: false`.

## 2.0.0 — 2026-07-08

### Changed (BREAKING) — universe-first experiment assignment

Experiments are now read through a **universe**, a mutual-exclusion pool: a device
user lands in **at most one** experiment per universe. You no longer read an
experiment by name — you ask a universe for an assignment.

```swift
let a = await client.universe("checkout").assign()   // auto-logs one exposure when enrolled
if a.enrolled, a.group == "treatment" { … }
let color = a.get("button_color", "blue")            // variant override ?? universe default ?? fallback
```

- **Removed** `ShipeasyClient.getExperiment(_:defaultParams:)` and
  `ShipeasyClient.logExposure(_:)`, and the `ExperimentResult` struct. There is no
  direct experiment read anymore.
- **Added** `ShipeasyClient.universe(_:) -> UniverseHandle`, whose
  `assign(logExposure: Bool = true) async -> Assignment` picks the ≤1 experiment
  the unit is enrolled in within the universe and **auto-logs a single exposure**
  when enrolled (pass `logExposure: false` to suppress).
- **Added** the public `struct Assignment: Sendable` — `name` / `group` (both
  optional; `nil` when not enrolled), the computed `enrolled`, and
  `get<T>(_:_:) -> T?` / `get(_:) -> Any?` which resolve a param as
  variant override ?? universe default ?? fallback. A not-enrolled unit still
  resolves `get()` to the universe defaults.
- The cached `/sdk/evaluate` response now carries a `universe` field on each
  experiment entry and a top-level `universes: { name: { defaults } }` map;
  enrolled `params` are pre-merged (universe defaults ⊕ variant) by the edge.

Migration: replace `getExperiment("exp") { … logExposure("exp") }` with
`universe("<universe>").assign()` and branch on `.group` / `.get(field, fallback)`
— the exposure is automatic.

## 1.0.0 — 2026-07-08

### Changed (BREAKING) — client-only pivot

The Swift SDK is now a **native client SDK for shipped Apple apps**
(iOS / macOS / tvOS / watchOS) and nothing else. `ShipeasyClient` (public client
key, server-side evaluation over `POST /sdk/evaluate`, cached reads, persisted
device `anonymous_id`) is the entire surface:

```swift
configureClient(clientKey: "pk_live_…")            // once, at app launch
await shipeasyClient()?.identify(["user_id": "u_123"])
let on = await shipeasyClient()?.getFlag("new_checkout") ?? false
```

`identify(_:)` / `reset()` / `refreshAssignments()`, the reads `getFlag` /
`getConfig` / `getExperiment` / `getKillswitch`, `track(_:properties:)` /
`logExposure(_:)`, and the `see()` error-reporting family are all dispatched by
`ShipeasyClient` (telemetry + reports tagged `client`).

### Removed (BREAKING)

The entire **server** surface is gone — use a server SDK (TS / Python / Go / …)
on the backend instead:

- `configure(apiKey:)` + `Client(user)` and the `Engine` actor (local rule
  evaluation over the server-key `GET /sdk/flags` · `/sdk/experiments` blobs).
- `getFlagDetail` / `FlagDetail` / `FlagReason`.
- `configureForTesting` / `configureForOffline` and the `overrideFlag` /
  `overrideConfig` / `overrideExperiment` / `clearOverrides` helpers — hermetic
  tests now inject an in-memory `AnonymousStore` + a stub `ShipeasyClient.Transport`.
- SSR: `bootstrapScriptTag` / `i18nScriptTag` and the `window.__SE_BOOTSTRAP`
  bootstrap.
- Public sticky-bucketing config (`StickyBucketStore` / `InMemoryStickyStore`),
  server `onChange`, and the servlet-style anon-id/cookie helpers. The client
  persists + echoes sticky state transparently.

## 0.14.0 — 2026-07-08 (unreleased)

### Added

- **Native mobile client (`ShipeasyClient`).** A first-class **client-key** SDK
  for shipped iOS / macOS / tvOS / watchOS apps, alongside the existing
  server-key `configure()` / `Client(user)` surface. It holds a **public client
  key** (safe to embed in an app binary — a server key never is), evaluates a
  single device user server-side over `POST /sdk/evaluate`, and caches the
  returned assignments for cheap local reads. Front door:

  ```swift
  configureClient(clientKey: "pk_live_…")            // once, at app launch
  await shipeasyClient()?.identify(["user_id": "u_123"])
  let on = await shipeasyClient()?.getFlag("new_checkout") ?? false
  ```

  `ShipeasyClient` exposes `identify(_:)` / `reset()` / `refreshAssignments()`,
  the reads `getFlag` / `getConfig` / `getExperiment` / `getKillswitch`, and
  `track(_:properties:)` / `logExposure(_:)`.

- **Persistent device `anonymous_id` (`AnonymousStore`).** The client resolves a
  stable anonymous bucketing id once and **persists it across app launches**, so
  a logged-out visitor buckets identically on every cold start (without this a
  fresh UUID per launch silently re-buckets every fractional rollout and
  experiment). Backed by `UserDefaults` by default; supply your own
  `AnonymousStore` to use the Keychain, an app-group container, or an in-memory
  map. Sticky-bucketing state returned by the edge is persisted and echoed back
  on each evaluation.

## 0.13.0 — 2026-07-08

### Added

- **SDK self-monitoring for internal errors.** When one of the SDK's last-resort
  guards (`safeRun`, wrapping the runtime reads `getFlag`/`getFlagDetail`/
  `getConfig`/`getKillswitch`/`getExperiment`) swallows an internal failure — a
  bug on Shipeasy's side, not the caller's — it now also reports that error to
  Shipeasy's own project so we can track and fix SDK bugs across every app the
  SDK runs in. This is a dedicated, baked-in destination (a public client-key
  ingest credential), entirely separate from your `see()` reporting: internal
  errors never land in your project or Errors tab. The report carries only the
  error itself plus a stable, deduped consequence (subject = the guarded
  operation, e.g. `flags.getDetail`) and is fire-and-forget — it can never slow
  down or break a read. On by default; opt out with
  `disableInternalErrorReporting: true` on `configure(apiKey:)`.

## 0.12.1 — 2026-07-07

### Fixed

- **Default API host now resolves.** The default `baseURL` pointed at the
  unregistered domain `https://edge.shipeasy.dev`, so every `configure()` fetch
  and every `getFlag`/`getConfig`/`getExperiment`/`track`/`see()` call failed
  with a DNS error unless `baseURL` was set explicitly. Corrected to the real
  edge origin `https://api.shipeasy.ai` — the host the docs, CLI, and curl
  snippets already use. Explicit `baseURL` overrides are unaffected.

## 0.12.0 — 2026-07-07

Fail-safe runtime reads + a leveled `logLevel` option (uniform cross-SDK
hardening, mirroring `@shipeasy/sdk`).

### Added

- **`LogLevel`** (`silent < error < warn < info < debug`) and a `logLevel:`
  parameter on `configure(...)` and `Engine.init(...)` (default `.warn`). It sets
  a process-global leveled logger that gates before writing to stderr; `.silent`
  mutes the SDK's own diagnostics entirely. Logging is best-effort and never
  throws or traps into caller code.

### Changed

- The two `see()`-before-a-client stderr writes now go through the leveled
  logger, and the previously-silent fire-and-forget dispatch failures in
  `track` / `logExposure` / `see()` are surfaced at `warn`.

### Fixed

- Hardened runtime reads against trapping on adversarial input: removed the
  force-unwrap in `AnonId.resolve` (`raw!` after `isValid`) and the
  `override!` force-unwrap in the SSR `cdnBase` helper. The bound `Client` reads
  (`getFlag` / `getFlagDetail` / `getConfig` / `getKillswitch` / `getExperiment`)
  and `track` / `logExposure` / `see()` remain `async`, non-throwing, and return
  safe defaults for any malformed rules blob. Setup/lifecycle throwing behaviour
  (`Client(_:)`, `configureForOffline`, `Engine.fromFile`, `initialize()`) is
  unchanged.

## 0.11.1

Linux build support (the SDK now compiles + tests on Linux, not just Apple).

### Fixed

- Replace the Apple-only `CryptoKit` SHA-256 with a dependency-free pure-Swift
  implementation (byte-identical output) so the SDK builds on Linux.
- Guard `URLSession`/`URLRequest` behind `#if canImport(FoundationNetworking)`
  and add a cross-platform `URLSession.data(for:)` (Linux swift-corelibs lacks the
  async form); guard the CoreFoundation `CFBooleanGetTypeID` extras check behind
  `#if canImport(Darwin)`.
- `ShipeasyAdmin`: fix the generated client's Linux build (MobileCoreServices /
  FoundationNetworking / CoreServices MIME guards).

## 0.11.0

Ship the generated OpenAPI **admin** client alongside the flags SDK.

### Added

- **`ShipeasyAdmin`** — a new SwiftPM library product exposing a generated
  (OpenAPI, URLSession, async/await) client for the Shipeasy **admin** API
  (flags / experiments / configs / kill switches / metrics / errors / ops — full
  CRUD + reads). Import with `import ShipeasyAdmin`; it is a separate module with
  zero external dependencies, so existing `import Shipeasy` (flags) consumers are
  unaffected unless they opt in. Generated from the admin OpenAPI spec via
  `openapi-generator` (see `apps/mobile` → `pnpm gen:clients swift`).

## 0.10.0

The uniform SDK DX standard (experiment-platform doc 23). The documented surface
is now exactly `configure()` (+ the test/offline siblings) and the bound
`try Client(user)`; the `Engine` actor stays public but undocumented.

### Added

- **`configureForTesting(...)`** (`async`) — no api key, zero network; seeds
  flags/configs/experiments overrides and registers the global engine so the bound
  `Client(user)` reads them. **Replaces** prior config (unlike `configure`'s
  first-config-wins) so a test suite can reconfigure between cases.
- **`configureForOffline(snapshot:path:...)`** (`async throws`) — evaluates the
  **real** rules from an in-memory snapshot or a JSON file, with overrides layered
  on top; also replaces prior config.
- **`configure(..., poll:)`** — `poll: true` starts the background poll internally
  (you never call `initialize()` yourself); `init` (default `true`) is the one-shot
  fetch.
- **Package-level helpers** so the docs never name the `Engine`: `overrideFlag`,
  `overrideConfig`, `overrideExperiment`, `clearOverrides`, `onChange`,
  `bootstrapScriptTag`, `i18nScriptTag` (all `async`) — delegating to the
  configured global engine.
- **`shipeasy-skill` executable** (`swift run shipeasy-skill install` / `print`) —
  the opt-in installer that copies the bundled agent skill into a consumer's
  project; the skill is a SwiftPM resource kept in sync by `gen-readme`.

### Changed

- `README.md` is now **generated** from `docs/` by the `gen-readme` executable
  (`swift run gen-readme`, which also syncs the embedded skill); CI enforces it.
  The docs were rewritten Engine-free around `configure()` + `Client`, with new
  `metrics/track` + `ops/see` snippet groups and specific placeholders.

## 0.9.0

- Add `track()`/`logExposure()` to the bound `Client` (experiments are now
  end-to-end Client-only; the Engine forms remain for advanced use).
  - `Client.track(_ event: String, properties: [String: Any] = [:])` records a
    conversion for the bound user — the unit is derived from the bound attribute
    map (`user_id`, else `anonymous_id`), so no id argument is needed. A no-op
    when the bound user has neither id.
  - `Client.logExposure(_ experiment: String)` emits an exposure for the bound
    user (re-evaluates and only emits when enrolled).
  - The unit-explicit `Engine.track(userId:eventName:properties:)` and
    `Engine.logExposure(userId:experiment:)` forms are unchanged.

## 0.8.0

- **BREAKING — `configure(...)` + user-bound `Client(user)`.** The two-part
  front door shared across every Shipeasy SDK (see
  `.agents/sdk-bound-client-spec.md`).
  - The heavyweight type that owns the API key, HTTP, the blob cache and the
    poll timer was **renamed `Client` → `Engine`** (still an `actor`; its full
    surface is unchanged — `forTesting()`, `fromSnapshot(...)`, `fromFile(_:)`,
    `override*`, `initialize()`/`initializeOnce()`, `track`, `logExposure`,
    `evaluate`, `bootstrapScriptTag`/`i18nScriptTag`, sticky bucketing, private
    attributes, and the `see()` instance methods). The `see()` default-client
    wiring now hooks off `Engine` construction / `configure(...)`.
  - The name **`Client` is now the lightweight, user-bound handle.** Configure
    once: `configure(apiKey:attributes:)` builds the single package-global
    `Engine`, stores the optional `attributes` transform, and fire-and-forgets
    the engine's one-shot fetch (pass `init: false` to skip it). Then construct
    one `Client` per user/request: `try Client(user)`. The `attributes`
    transform runs **once in the constructor** and the resulting attribute map
    is bound, so every method takes **NO user argument**:
    `await Client(["user_id": "u1"]).getFlag("new_checkout")`.
  - New public symbols: `func configure(apiKey:attributes:…) -> Engine`,
    `struct Client`, `typealias AttributesFn = (Any) -> [String: Any]`,
    `struct NotConfiguredError`, `func globalEngine() -> Engine?`,
    `func resetGlobalConfig()`, and `Engine.getKillswitch(_:switchKey:)`.
  - `Client` methods are `async` (they forward to the `Engine` actor):
    `getFlag(_:)`, `getFlag(_:default:)`, `getFlagDetail(_:)`, `getConfig(_:)`,
    `getConfig(_:default:)`, `getExperiment(_:defaultParams:)`,
    `getKillswitch(_:switchKey:)`. Construction is synchronous and **throws
    `NotConfiguredError`** when `configure(...)` was not called — a loud, local
    failure.
  - `configure(...)` is first-config-wins (idempotent), matching the
    default-engine `see()` idempotency.
  - Also aligns `SDK_VERSION` (was lagging at `0.6.0`) with the `VERSION` file.
  - **Migration:** rename your existing `Client(apiKey:)` heavyweight usage to
    `Engine(apiKey:)` (or adopt `configure(apiKey:)`), and rename
    `Client.forTesting()` / `Client.fromSnapshot(...)` / `Client.fromFile(...)`
    to `Engine.…`. The new `Client(user)` is the per-request handle.

## 0.7.0

- **SSR bootstrap script-tag helpers.** New `Client.evaluate(user)`
  batch-evaluate (every gate/config/experiment → a `["flags", "configs",
  "experiments", "killswitches"]` payload) plus `bootstrapScriptTag` and
  `i18nScriptTag`, which emit the cross-platform declarative `<script>` tags
  carrying the SSR payload as `data-*` attributes. The static `se-bootstrap.js`
  loader hydrates `window.__SE_BOOTSTRAP` and writes the `__se_anon_id` cookie so
  the browser buckets identically to the server. **No SDK key is embedded** in
  the bootstrap tag.

## 0.6.0

- **`see()` structured error reporting.** New fluent grammar for reporting
  handled errors with their *product consequence*, mirroring `@shipeasy/sdk`
  and the other server SDKs. Instance methods on `Client`
  (`see(_:)`, `seeViolation(_:)`, `controlFlowException(_:)`) and package-level
  functions (`see`, `seeViolation`, `controlFlowException`) backed by a default
  client registered when a `Client` is constructed (last wins; override with
  `setDefaultClient(_:)`). A global `see()` before any client logs a warning and
  no-ops — it never crashes. The chain reads synchronously —
  `client.see(error).causesThe("checkout").to("use cached prices")` — because
  `see`/`seeViolation`/`controlFlowException` are `nonisolated` and return a
  plain (non-actor) `SeeChain`; `to(_:)` is the terminal that builds the event
  and fire-and-forgets the POST to `/collect` via a detached `Task` onto the
  actor. `causesThe(_:)` and `extras(_:)` are chainable setters callable in any
  order before `to(_:)`; `to(_:)` is idempotent and a chain that never calls
  `to(_:)` sends nothing. Events carry `type:"error"`, `kind`
  (`caught`/`violation`), `error_type`, `message`, optional `stack` (current
  call stack, best-effort — Swift has no per-throw stack), `subject`, `outcome`,
  sanitized `extras`, `side:"server"`, `env`, the new `sdk_version`, and `ts`.
  Extras are sanitized (≤20 keys, 200-char string values, only
  String/number/Bool, nil/NSNull dropped) and the client's private attributes
  are stripped. A per-process spam limiter (30s dedup, 25-send cap) bounds
  network chatter. `controlFlowException(_:).because(_:)` marks an exception as
  expected and reports **nothing** (its `.extras()` are local-debug only). No-op
  in local/`forTesting()` mode, like `track()`.

## Unreleased

- **Private attributes.** New `privateAttributes: [String]` client option. The
  server evaluates locally, so private attrs never leave for evaluation; the
  only egress is `/collect`, where the listed keys are now stripped from every
  outbound `track()` payload. Matches the TS reference SDK (LD/Statsig parity).
- **Manual server exposure.** Added `logExposure(userId:experiment:)`. The
  server never auto-logs; this re-evaluates the experiment for the user and, if
  enrolled, POSTs a single `{type:"exposure", experiment, group, user_id, ts}`
  to `/collect`. No-op in local mode or when the user isn't enrolled.
- **Sticky bucketing.** New `StickyBucketStore` protocol
  (`get(_:) -> [String: StickyEntry]?`, `set(_:_:_:)`), `StickyEntry`
  (`group` + `salt8`), and a built-in `InMemoryStickyBucketStore`. Supply a
  store via the `Client(... stickyStore:)` initializer or
  `Client.fromSnapshot(... stickyStore:)`. When present, experiment eval — after
  the holdout, before allocation — honors a stored assignment whose `salt8`
  still matches the experiment salt prefix (skipping the allocation gate and
  returning the stored group without re-picking), and persists every fresh pick.
  A salt-prefix mismatch or a vanished group re-buckets and overwrites the
  entry. Absent ⇒ deterministic (fully backward compatible). Matches doc 20 §2
  and the TS reference SDK.
- **`bucketBy` in experiment evaluation.** Experiments now honor an optional
  `bucketBy` attribute (e.g. `company_id`) so a whole org buckets together:
  when set and present on the user it drives the holdout, allocation, AND group
  hashes (a non-empty string is used as-is, a number is stringified); when
  absent it falls back to `user_id ?? anonymous_id`, matching the canonical
  TS/core implementation and gate bucketing.
- **Default values on `getFlag`/`getConfig`.** Added optional `default:`
  parameters: `getFlag(_:user:default:)` returns the default only when the flag
  cannot be evaluated (client not ready or flag not found) — never when it
  evaluates to `false`. `getConfig(_:default:)` returns the default when the key
  is absent. The original two-argument forms are unchanged.
- **Flag evaluation detail.** Added `FlagDetail { value, reason }`, the
  `FlagReason` enum (`OVERRIDE`, `CLIENT_NOT_READY`, `FLAG_NOT_FOUND`, `OFF`,
  `RULE_MATCH`, `DEFAULT`), and `getFlagDetail(_:user:)`. The reason is computed
  at the SDK boundary without changing the canonical eval; `getFlag` now
  delegates to it. The usage beacon is emitted exactly once per non-override
  evaluation.
- **Change listeners.** `onChange(_:)` registers a `@Sendable` listener fired
  after a fetch applies new data (HTTP 200, not 304) and returns an unsubscribe
  closure. Listeners never fire in local (test/snapshot) mode.
- **Offline snapshot data source.** `Client.fromFile(_:)` and
  `Client.fromSnapshot(flags:experiments:)` build a no-network, immediately-ready
  client from JSON blobs (telemetry off, `initialize`/`initializeOnce`/`track`
  no-op). Evaluations run the real eval against the snapshot; overrides apply on
  top.
- **Local-override test utility.** `Client.forTesting()` builds a no-network,
  no-key, immediately-ready client (`initialize()`/`initializeOnce()` and
  `track(...)` are no-ops, telemetry disabled). New override setters —
  `overrideFlag(_:_:)`, `overrideConfig(_:_:)`,
  `overrideExperiment(_:group:params:)`, and `clearOverrides()` — let tests seed
  deterministic values; an override always wins over live evaluation. The
  setters also work on a normal network-backed client. See the README "Testing"
  section.

## 0.3.0

- **Anonymous bucketing (`__se_anon_id`).** Added `AnonId` — Foundation-only
  primitives (`mint`, `isValid`, `read(cookieHeader:)`, `resolve(cookieHeader:)`,
  `setCookieHeader(_:secure:)`) for the shared `__se_anon_id` first-party cookie.
  This SDK is framework-agnostic (Apple platforms + server-side Swift), so it
  ships helpers rather than a middleware. Implements the cross-SDK contract in
  `18-identity-bucketing.md`.
- **Eval fix (no-unit gate rule).** A request with no `user_id`/`anonymous_id`
  now resolves a fully-rolled (100%) gate as **on** instead of always off; a
  fractional gate is still off until a stable unit exists. Matches the
  TypeScript reference SDK. Targeting rules are still evaluated first.

## 0.2.0

- Per-evaluation usage telemetry (fire-and-forget, on by default).

## 0.1.0

- Initial release: feature flags, configs, experiments, metric tracking.
