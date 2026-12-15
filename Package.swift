// swift-tools-version:5.9
import PackageDescription

// The client SDK is a small core plus feature modules. An app adds only the
// library products it uses (`ShipeasyCore` + e.g. `ShipeasyFlags` and
// `ShipeasyErrors`) and lists the matching descriptors in the one
// `configureClient(clientKey:modules:)` call. `Shipeasy` stays the full barrel:
// every module, registered by default, so existing integrations are unchanged.
//
// Isolation rule (sdk-design skill, "every SDK is modular"): ShipeasyCore
// depends on nothing; every feature module depends on ShipeasyCore only, plus
// the internal ShipeasyRelease state where it reads the `/sdk/evaluate` result.
// No feature module depends on another. CI checks the graph
// (`swift package dump-package`, tests.yml) and every target's imports
// (`--explicit-target-dependency-import-check error`).
let core: Target.Dependency = "ShipeasyCore"
let release: Target.Dependency = "ShipeasyRelease"

/// Feature module targets and their allowed dependencies.
let featureModules: [(name: String, dependencies: [Target.Dependency])] = [
    ("ShipeasyFlags", [core, release]),        // flags, kill switches, dynamic configs
    ("ShipeasyExperiments", [core, release]),  // universes, assign(), exposures, sticky
    ("ShipeasyEvents", [core]),                // track()
    ("ShipeasyErrors", [core]),                // see() family
    ("ShipeasyI18n", [core]),                  // t(), locale(), formatters
]

let package = Package(
    name: "Shipeasy",
    platforms: [.macOS(.v12), .iOS(.v15), .tvOS(.v15), .watchOS(.v8)],
    products: [
        // Native client SDK for shipped Apple apps (iOS / macOS / tvOS / watchOS).
        // Public client key, server-side evaluation over POST /sdk/evaluate,
        // persisted device anonymous_id. The full barrel: every module.
        .library(name: "Shipeasy", targets: ["Shipeasy"]),
        // Modular entry points: core + only the modules you use.
        .library(name: "ShipeasyCore", targets: ["ShipeasyCore"]),
    ] + featureModules.map { .library(name: $0.name, targets: [$0.name]) } + [
        // Generated OpenAPI admin client (the Shipeasy admin API — flags/experiments/
        // configs/metrics/errors/ops CRUD + reads). URLSession-based, its own module
        // so flags-SDK (`Shipeasy`) consumers don't pull it unless they import it.
        // Depends on AnyCodable (freeform JSON, e.g. connector configs) — that dep is
        // scoped to THIS target only. Regenerate with `apps/mobile` → `pnpm gen:clients swift`.
        .library(name: "ShipeasyAdmin", targets: ["ShipeasyAdmin"]),
        // Opt-in CLIs (not part of the library product consumers import):
        //  - shipeasy-skill: install the bundled agent skill into a project.
        //  - gen-readme:     regenerate README.md from docs/ (+ sync the skill).
        .executable(name: "shipeasy-skill", targets: ["shipeasy-skill"]),
        .executable(name: "gen-readme", targets: ["gen-readme"]),
    ],
    dependencies: [
        // Only ShipeasyAdmin uses it (freeform JSON). The client SDK targets
        // link nothing external.
        .package(url: "https://github.com/Flight-School/AnyCodable", .upToNextMajor(from: "0.6.1")),
    ],
    targets: [
        // Shared infrastructure only: key, URLs, env, network gate, logging,
        // telemetry, internal error reporting, identity, /collect, the
        // ShipeasyClient handle, the module registry. No feature logic.
        .target(name: "ShipeasyCore"),
        // Internal (no product): the one `/sdk/evaluate` result flags and
        // experiments both read. Registered by FlagsModule / ExperimentsModule;
        // without either, nothing calls /sdk/evaluate.
        .target(name: "ShipeasyRelease", dependencies: [core]),
    ] + featureModules.map { .target(name: $0.name, dependencies: $0.dependencies) } + [
        // The barrel: re-exports every module and registers them all by default.
        .target(name: "Shipeasy", dependencies: [core] + featureModules.map { .target(name: $0.name) }),
        .target(
            name: "ShipeasyAdmin",
            dependencies: [.product(name: "AnyCodable", package: "AnyCodable")]
        ),
        .executableTarget(
            name: "shipeasy-skill",
            resources: [.copy("SKILL.md")]
        ),
        .executableTarget(name: "gen-readme"),
        .testTarget(
            name: "ShipeasyTests",
            dependencies: ["Shipeasy", core, release] + featureModules.map { .target(name: $0.name) },
            // Golden i18n message vectors, vendored byte-for-byte from the
            // shipeasy monorepo (packages/core/src/i18n/__fixtures__/).
            resources: [.copy("Fixtures/i18n-message-vectors.json")]
        ),
        // Compiles against ShipeasyCore + ShipeasyFlags ONLY — proves a
        // flags-only app builds and reads a flag without any other module.
        .testTarget(
            name: "ShipeasyFlagsOnlyTests",
            dependencies: [core, "ShipeasyFlags"]
        ),
    ]
)
