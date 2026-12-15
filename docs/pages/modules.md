# Modules — link only what you use

The SDK is one small core plus five feature modules, each its own SwiftPM
library product. Depend on `ShipeasyCore` and the module products you use, list
the matching modules in the one `configureClient` call, and nothing else reaches
your binary or the network — no `/sdk/evaluate` round-trip in an errors-only
app, no ICU formatter unless you translate.

```swift
// Package.swift — your app target
.target(
    name: "YourApp",
    dependencies: [
        .product(name: "ShipeasyCore", package: "sdk-swift"),
        .product(name: "ShipeasyFlags", package: "sdk-swift"),
        .product(name: "ShipeasyErrors", package: "sdk-swift"),
    ]
)
```

```swift
import ShipeasyCore
import ShipeasyFlags
import ShipeasyErrors

// Once, at app launch: the PUBLIC client key plus the modules to run.
configureClient(clientKey: "pk_live_…", modules: [FlagsModule(), ErrorsModule()])

let on = await shipeasyClient()?.getFlag("new_checkout") ?? false
see(error).causesThe("checkout").to("use cached prices")
```

Reads do not change: `shipeasyClient()` returns the same `ShipeasyClient` actor,
and each module adds its methods to it (`getFlag` comes from `ShipeasyFlags`,
`track` from `ShipeasyEvents`, and so on).

## The modules

| Module | Product (`import`) | Pass | Covers | Network |
| --- | --- | --- | --- | --- |
| flags | `ShipeasyFlags` | `FlagsModule()` | `getFlag`, `getConfig`, `getKillswitch`, `overrideFlag` / `overrideConfig` | `/sdk/evaluate` on `identify` / `reset` / `refreshAssignments` |
| experiments | `ShipeasyExperiments` | `ExperimentsModule()` | `universe(name).assign()`, `Assignment`, exposures, sticky bucketing, `overrideExperiment` | `/sdk/evaluate` (shared with flags); `/collect` for exposures |
| events | `ShipeasyEvents` | `EventsModule()` | `track(_:properties:)` | `/collect` when you track |
| errors | `ShipeasyErrors` | `ErrorsModule()` | `see()` / `seeViolation()` / `controlFlowException()`, `correlate(_:)` | `/collect` when you report |
| i18n | `ShipeasyI18n` | `I18nModule(profile:)` | `loadStrings`, `t`, `locale`, `format` | `/sdk/i18n/strings` at launch (named profile) or on first `t()` |

There is no bug-reports module in Swift: this SDK has no public bug /
feature intake to expose.

**Core** (`ShipeasyCore`) is what every module builds on: `configureClient`,
`shipeasyClient()` / `resetClientConfig()`, the `ShipeasyClient` actor with
`identify` / `reset` / `refreshAssignments` / `anonymousId`, the persisted
`AnonymousStore`, the network switch and environment defaults, logging, usage
telemetry, the SDK's own error reporting, the `/collect` transport, and
`clearOverrides` / `removeOverride` / `overridesSnapshot`. It holds no feature
logic and depends on no module.

`flags` and `experiments` read one shared `/sdk/evaluate` result, so listing
both costs one request per `identify`, not two. Listing `ExperimentsModule()`
alone does not answer `getFlag` — that still needs `FlagsModule()`.

## i18n options

The i18n settings are options of the module:

```swift
configureClient(
    clientKey: "pk_live_…",
    modules: [I18nModule(profile: "ru:prod", cdnBaseURL: URL(string: "https://cdn.shipeasy.ai")!, cacheTTL: 60)]
)
```

| `I18nModule` option | Default | Purpose |
| --- | --- | --- |
| `profile` | `nil` → project default profile | The profile `t()` / `locale()` / `format()` read. Naming one fetches its strings at launch. |
| `cdnBaseURL` | `https://cdn.shipeasy.ai` | Where strings are fetched from. |
| `cacheTTL` | `60` | Seconds a fetched profile is reused before `t()` refreshes it in the background. |

## Calling a module you did not configure

If you did not add a module's product, its methods do not exist — the compiler
tells you. If the code is linked (for example through the `Shipeasy` barrel)
but the module is not in `modules:`, reads never throw or trap. The call logs
**one** warning per module and API, naming the module and product to add, and
returns the same default as a client that has not evaluated yet:

| Call | Without its module |
| --- | --- |
| `getFlag(name, default:)` | `default` (`false`) |
| `getConfig(name, default:)` | `default` (`nil`) |
| `getKillswitch(name)` | `false` |
| `universe(name).assign()` | a not-enrolled `Assignment` (`get` returns your fallback), no exposure |
| `track(...)` | nothing sent |
| `see(error)...` / `seeViolation(...)` | a no-op chain, nothing sent |
| `t(key, fallback:, vars)` | the rendered fallback, or the key |
| `locale()` / `format()` | `"en"` / formatters bound to `"en"` |
| `loadStrings()` | `false`, nothing fetched |

Test helpers are the exception: `overrideFlag`, `overrideConfig` and
`overrideExperiment` **fail loudly** when their module is not configured — an
error log plus an `assertionFailure`, which stops a debug build or test run —
because an override that silently does nothing hides a broken test. Release
builds log the error only.

`modules: []` is a valid, identity-only client: it makes no request at all.

## Keep the full barrel

The `Shipeasy` product still re-exports core and every module, and its
`configureClient` without `modules:` registers all of them. Every existing
integration keeps working without a change:

```swift
import Shipeasy

configureClient(clientKey: "pk_live_…")                    // every module
configureClient(clientKey: "pk_live_…", profile: "ru:prod") // every module, i18n profile set
```

Under the barrel you may still pass `modules:` to run fewer of them (their code
is linked, but they fetch and answer nothing). The barrel's `profile:`,
`cdnBaseURL:` and `i18nCacheTTL:` options exist only on the call without
`modules:`; with an explicit list, set them on `I18nModule(...)`.

## Tests

`ShipeasyClient(clientKey:…, transport:, modules: [...])` takes the same list,
so a test builds exactly the modules the code under test reads. Under the
`Shipeasy` barrel, `ShipeasyClient(clientKey:…)` without `modules:` builds every
module. `client.hasModule("flags")` reports what a client runs. See
[testing](testing.md).
