# CLAUDE.md — Shipeasy (Swift)

Guidance for AI agents (and humans) working in this repository.

## What this is

The **native client** Swift SDK for [Shipeasy](https://shipeasy.ai) — for shipped
**iOS / macOS / tvOS / watchOS** apps only. Feature flags, dynamic configs, kill
switches, A/B experiments, metric tracking, i18n, and `see()` error reporting, using the
**public client key** (`pk_…`, safe to embed). `ShipeasyClient` evaluates the
device user server-side over `POST /sdk/evaluate`, caches the assignments for cheap
local reads, and **persists the device `anonymous_id` across launches**. There is
**no server surface** — a backend uses a server SDK (TS / Python / Go / …). Library
source is split per module (see "Modules" below); tests under
`Tests/ShipeasyTests/` and `Tests/ShipeasyFlagsOnlyTests/` (XCTest).
`ShipeasyClient` is a Swift `actor`, so reads are `async`.

There is **no OpenFeature provider** in Swift (the Swift OpenFeature ecosystem is
immature) — `getFlag` is the interop surface. i18n (`loadStrings` / `t` / `locale`
/ `format`, Sources/ShipeasyI18n/I18n.swift) renders dashboard-published strings with
the client key; it has **no HTML tag helpers** (inline data / loader script /
head tags are for server-rendered pages — a native app has no `<head>`).

## Modules

The SDK is a core plus five modules, one SwiftPM target + library product each
(sdk-design skill, "every SDK is modular"):

| Target | Descriptor | Holds |
| --- | --- | --- |
| `ShipeasyCore` | — | key/URLs/env, network gate, `Log`, telemetry, `InternalReport` + the `/collect` error event builder (`SeeEvent.swift`), identity + `AnonymousStore`, `/collect` `send`, the `ShipeasyClient` actor, `configureClient(clientKey:…modules:)`, the module registry (`Modules.swift`). No feature logic. |
| `ShipeasyRelease` | (internal, no product) | the shared `/sdk/evaluate` result; registered via `requires` by flags + experiments |
| `ShipeasyFlags` | `FlagsModule()` | `getFlag` / `getConfig` / `getKillswitch`, `overrideFlag` / `overrideConfig` |
| `ShipeasyExperiments` | `ExperimentsModule()` | `universe(_:).assign()`, exposures, `overrideExperiment` |
| `ShipeasyEvents` | `EventsModule()` | `track` |
| `ShipeasyErrors` | `ErrorsModule()` | the public `see()` chain, `correlate` |
| `ShipeasyI18n` | `I18nModule(profile:…)` | `loadStrings` / `t` / `locale` / `format`, ICU formatter |
| `Shipeasy` | — | the barrel: `@_exported import`s every module; adds `configureClient` / `ShipeasyClient.init` WITHOUT `modules:` that register all of them |

Rules: a module adds its API as an `extension ShipeasyClient` and keeps its
state in a `ShipeasyModuleState` class looked up by name in `client.modules`.
Core never imports a module; a module imports only core (+ `ShipeasyRelease`
for flags/experiments). Shared internals are `package` access. A read whose
module is not registered calls `MissingModule.warn` (one warning per
module + API) and returns its not-ready default; test helpers call
`MissingModule.fail`. Isolation is enforced by Package.swift's `featureModules`
table, the CI graph check + `--explicit-target-dependency-import-check error`,
and `Tests/ShipeasyFlagsOnlyTests` (depends on core + flags only; also scans
each target's imports). Docs: `docs/pages/modules.md`.

## The documented public surface (this is a contract)

Users are taught exactly **two** things, and the docs must never drift from them:

1. **`configureClient(clientKey:)`** — call once at app launch (idempotent,
   first-config-wins). Returns the process-global `ShipeasyClient`; fetch it later
   with `shipeasyClient()`. With the modular products it takes the explicit
   `modules:` list (`[FlagsModule(), ErrorsModule()]`); the barrel's call
   without `modules:` registers every module.
2. **`ShipeasyClient`** — the actor for *everything*: `identify(_:)` / `reset()` /
   `refreshAssignments()`, the reads `getFlag` / `getConfig` / `getKillswitch`,
   universe assignment via `universe(_:).assign()`, `track(_:properties:)`, and
   i18n — `loadStrings(profile:force:)` (async) plus the synchronous
   `t(_:fallback:_:profile:)` / `locale(profile:)` / `format(profile:)`. The i18n profile is a
   `configureClient(profile:)` option (or `I18nModule(profile:)` in the
   modules list), never a separate init.

Plus the package-level `see()` / `seeViolation()` / `controlFlowException()` error
reporting (dispatched by the configured client), the `AnonymousStore` protocol +
`UserDefaultsAnonymousStore` (pluggable persistence), and `resetClientConfig()`
(tests only).

**Never reintroduce a server surface.** No `configure(apiKey:)`, `Client(user)`,
`Engine`, local rule evaluation, SSR/bootstrap tags, or server framework wiring —
those were removed at 1.0.0. New capability gets a `ShipeasyClient` method or a
package-level client affordance, then is documented through it.

## HARD RULE: change the SDK → update the docs in the SAME change

`docs/` is the published, user-facing source of truth (rendered at
<https://shipeasy-ai.github.io/sdk-swift/> and ingested by the Shipeasy CLI/MCP
`docs` tooling and the central docs portal). Any change to the SDK's **public API
or behaviour** updates the relevant `docs/pages/*.md`, the matching
`docs/snippets/**`, and `docs/skill/SKILL.md` in the same commit; new
page/snippet/placeholder → also `docs/manifest.json`. See
[`docs/CLAUDE.md`](docs/CLAUDE.md).

**`README.md` is generated — do not hand-edit it.** It is assembled from the docs
by the `gen-readme` executable (which also re-syncs the embedded
`Sources/shipeasy-skill/SKILL.md`). After editing `docs/`, run:

```bash
swift run gen-readme
```

CI (`.github/workflows/tests.yml`) re-runs it and fails if `README.md` or the
embedded skill drifts.

## Versioning & release

- Bump **both** the `VERSION` file and `SDK_VERSION` in `Sources/ShipeasyCore/Version.swift`
  (kept in sync — `SDK_VERSION` is sent on every `see()` event), and add a
  `CHANGELOG.md` entry.
- Bump the `from:` in the SwiftPM snippets too — `README.md`,
  `docs/pages/installation.md`, `docs/skill/SKILL.md`. `from: "x"` resolves to
  `>=x <x+1`, so a stale one does not merely look old: it pins every reader to
  an old major and keeps them there. It said `1.0.0` through all of 2.x and 3.x.
- Publishing is **push-to-`main`**: the publish workflow self-tags `v$VERSION` and
  SwiftPM serves the tag. A version-bumped push to `main` IS the release.

## Checks before you commit

- `swift build --build-tests --explicit-target-dependency-import-check error`
  and `swift test` (the suite is hermetic — no network). `swift test`
  needs XCTest (full Xcode on macOS, or the Linux toolchain); CI runs both macOS +
  Linux. New public behaviour ships with a test.
- Docs updated per the hard rule; `docs/manifest.json` stays valid JSON and every
  path it lists exists.
- `swift run gen-readme` and commit the result (CI checks it's in sync).
