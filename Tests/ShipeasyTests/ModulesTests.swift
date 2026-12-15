import XCTest
@testable import Shipeasy
@testable import ShipeasyCore
@testable import ShipeasyErrors

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// The modular contract (sdk-design skill, "every SDK is modular"):
//   - configureClient(modules:) runs ONLY the listed modules — no network call
//     for a module the app did not ask for;
//   - a read/track/see whose module is missing logs ONE warning and returns the
//     not-ready default — it never throws or traps;
//   - a test helper (overrideFlag, …) whose module is missing fails loudly;
//   - the `Shipeasy` barrel registers every module, so existing apps are
//     unchanged.
final class ModulesTests: ShipeasyProdEnvTestCase {

    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []
        private var messages: [String] = []
        func path(_ p: String) { lock.lock(); paths.append(p); lock.unlock() }
        func message(_ m: String) { lock.lock(); messages.append(m); lock.unlock() }
        var allPaths: [String] { lock.lock(); defer { lock.unlock() }; return paths }
        var allMessages: [String] { lock.lock(); defer { lock.unlock() }; return messages }
        func count(_ suffix: String) -> Int { allPaths.filter { $0.hasSuffix(suffix) }.count }
        func warnings(containing s: String) -> Int { allMessages.filter { $0.contains(s) }.count }
    }

    final class MemStore: AnonymousStore, @unchecked Sendable {
        private let lock = NSLock()
        private var map: [String: String] = [:]
        func get(_ key: String) -> String? { lock.lock(); defer { lock.unlock() }; return map[key] }
        func set(_ key: String, _ value: String) { lock.lock(); map[key] = value; lock.unlock() }
    }

    private var rec = Recorder()

    override func setUp() {
        super.setUp()
        rec = Recorder()
        MissingModule.resetWarningsForTests()
        let r = rec
        Log.setSink { _, msg in r.message(msg) }
        resetClientConfig()
    }

    override func tearDown() {
        Log.setSink(nil)
        MissingModule.setFailHandlerForTests(nil)
        MissingModule.resetWarningsForTests()
        resetClientConfig()
        super.tearDown()
    }

    private var transport: ShipeasyClient.Transport {
        let r = rec
        return { req in
            r.path(req.url?.path ?? "")
            var body: [String: Any] = [:]
            if req.url?.path.hasSuffix("/sdk/evaluate") == true {
                body = [
                    "flags": ["f": true],
                    "configs": [:],
                    "killswitches": [:],
                    "experiments": ["exp": ["inExperiment": true, "group": "treatment", "universe": "u", "params": ["color": "green"]]],
                    "universes": ["u": ["defaults": ["color": "blue"]]],
                ]
            } else if req.url?.path.hasSuffix("/sdk/i18n/strings") == true {
                body = ["locale": "ru", "strings": ["hi": "привет"]]
            }
            let data = try JSONSerialization.data(withJSONObject: body)
            return (data, HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    private func client(_ modules: [any ShipeasyModule]) -> ShipeasyClient {
        ShipeasyClient(
            clientKey: "pk", isNetworkEnabled: true, isTrackingEnabled: false,
            store: MemStore(), transport: transport, modules: modules
        )
    }

    /// Let fire-and-forget `/collect` Tasks land.
    private func settle() async { try? await Task.sleep(nanoseconds: 100_000_000) }

    // MARK: Barrel

    func testBarrelInitRegistersEveryModule() {
        let c = ShipeasyClient(clientKey: "pk", isNetworkEnabled: false, store: MemStore())
        for name in ["flags", "experiments", "events", "errors", "i18n"] {
            XCTAssertTrue(c.hasModule(name), "barrel is missing \(name)")
        }
    }

    func testBarrelConfigureClientRegistersEveryModule() {
        let c = configureClient(clientKey: "pk", isNetworkEnabled: false, store: MemStore())
        for name in ["flags", "experiments", "events", "errors", "i18n"] {
            XCTAssertTrue(c.hasModule(name), "barrel configureClient is missing \(name)")
        }
    }

    func testConfigureClientWithModulesRunsOnlyThose() {
        let c = configureClient(clientKey: "pk", isNetworkEnabled: false, store: MemStore(), modules: [FlagsModule(), ErrorsModule()])
        XCTAssertTrue(c.hasModule("flags"))
        XCTAssertTrue(c.hasModule("errors"))
        XCTAssertFalse(c.hasModule("experiments"))
        XCTAssertFalse(c.hasModule("events"))
        XCTAssertFalse(c.hasModule("i18n"))
    }

    // MARK: Network is limited to configured modules

    func testErrorsOnlyNeverCallsEvaluate() async {
        let c = client([ErrorsModule()])
        await c.identify([:])
        await c.refreshAssignments()
        await c.reset()
        XCTAssertEqual(rec.count("/sdk/evaluate"), 0)
        XCTAssertEqual(rec.allPaths, [])
    }

    func testEmptyModuleListMakesNoRequests() async {
        let c = client([])
        await c.identify([:])
        await settle()
        XCTAssertEqual(rec.allPaths, [])
    }

    func testFlagsCallsEvaluateOnIdentify() async {
        let c = client([FlagsModule()])
        await c.identify([:])
        XCTAssertEqual(rec.count("/sdk/evaluate"), 1)
        let on = await c.getFlag("f")
        XCTAssertTrue(on)
    }

    func testExperimentsAloneCallsEvaluateAndAssigns() async {
        let c = client([ExperimentsModule()])
        await c.identify([:])
        XCTAssertEqual(rec.count("/sdk/evaluate"), 1)
        let a = await c.universe("u").assign(logExposure: false)
        XCTAssertEqual(a.group, "treatment")
        XCTAssertEqual(a.get("color", ""), "green")
    }

    func testFlagsAndExperimentsShareOneEvaluate() async {
        let c = client([FlagsModule(), ExperimentsModule()])
        await c.identify([:])
        XCTAssertEqual(rec.count("/sdk/evaluate"), 1)
        let on = await c.getFlag("f")
        let a = await c.universe("u").assign(logExposure: false)
        XCTAssertTrue(on)
        XCTAssertEqual(a.group, "treatment")
    }

    func testI18nIsNotFetchedWithoutItsModule() async {
        let c = client([FlagsModule()])
        _ = c.t("hi")
        await settle()
        XCTAssertEqual(rec.count("/sdk/i18n/strings"), 0)
    }

    func testI18nModuleProfilePrefetchesAtLaunch() async {
        configureClient(
            clientKey: "pk", isNetworkEnabled: true, isTrackingEnabled: false,
            store: MemStore(), transport: transport, modules: [I18nModule(profile: "ru:prod")]
        )
        await settle()
        XCTAssertEqual(rec.count("/sdk/i18n/strings"), 1)
        XCTAssertEqual(rec.count("/sdk/evaluate"), 0)
        XCTAssertEqual(shipeasyClient()?.t("hi"), "привет")
    }

    // MARK: Missing module: one warning, not-ready default

    func testFlagReadsWithoutFlagsModuleWarnOnceAndReturnDefaults() async {
        let c = client([EventsModule()])
        await c.identify([:])
        let a = await c.getFlag("f")
        let b = await c.getFlag("f", default: true)
        let cfg = await c.getConfig("cfg", default: 7) as? Int
        let ks = await c.getKillswitch("ks")
        XCTAssertFalse(a)
        XCTAssertTrue(b)
        XCTAssertEqual(cfg, 7)
        XCTAssertFalse(ks)
        XCTAssertEqual(rec.warnings(containing: "getFlag() needs the flags module"), 1)
        XCTAssertEqual(rec.warnings(containing: "add FlagsModule() (import ShipeasyFlags)"), 3)
    }

    func testAssignWithoutExperimentsModuleIsNotEnrolled() async {
        let c = client([FlagsModule()])
        await c.identify([:])
        let a = await c.universe("u").assign()
        _ = await c.universe("u").assign()
        XCTAssertFalse(a.enrolled)
        XCTAssertNil(a.group)
        XCTAssertEqual(a.get("color", "fallback"), "fallback")
        XCTAssertEqual(rec.warnings(containing: "universe().assign() needs the experiments module"), 1)
        await settle()
        XCTAssertEqual(rec.count("/collect"), 0, "no exposure without the experiments module")
    }

    func testTrackWithoutEventsModuleSendsNothing() async {
        let c = client([FlagsModule()])
        await c.track("purchase", properties: ["value": 1])
        await c.track("purchase")
        await settle()
        XCTAssertEqual(rec.count("/collect"), 0)
        XCTAssertEqual(rec.warnings(containing: "track() needs the events module"), 1)
    }

    func testSeeWithoutErrorsModuleIsANoOp() async {
        let c = client([FlagsModule()])
        c.see(URLError(.badURL)).causesThe("checkout").to("use cached prices")
        c.seeViolation("v").to("x")
        see(URLError(.badURL)).to("y") // package-level, default client = c
        await settle()
        XCTAssertEqual(rec.count("/collect"), 0)
        XCTAssertEqual(rec.warnings(containing: "see() needs the errors module"), 1, "one warning per module + API")
        XCTAssertEqual(rec.warnings(containing: "seeViolation() needs the errors module"), 1)
    }

    func testI18nWithoutModuleReturnsFallbackAndWarnsOnce() async {
        let c = client([FlagsModule()])
        XCTAssertEqual(c.t("hi"), "hi")
        XCTAssertEqual(c.t("hi", fallback: "Hello {{name}}", ["name": "Ana"]), "Hello Ana")
        XCTAssertEqual(c.locale(), "en")
        let loaded = await c.loadStrings()
        XCTAssertFalse(loaded)
        XCTAssertEqual(rec.warnings(containing: "t() needs the i18n module"), 1)
    }

    func testOverridesSnapshotKeepsItsShapeWithoutModules() async {
        let c = client([])
        let snap = await c.overridesSnapshot()
        XCTAssertEqual(Set(snap.keys), ["flags", "configs", "experiments"])
        await c.clearOverrides()
        await c.removeOverride(kind: "flag", name: "x")
    }

    // MARK: Test helpers fail loudly

    func testOverrideHelpersWithoutTheirModuleFailLoudly() async {
        let failures = Recorder()
        MissingModule.setFailHandlerForTests { failures.message($0) }
        let c = client([EventsModule()])
        await c.overrideFlag("f", true)
        await c.overrideConfig("cfg", 1)
        await c.overrideExperiment("exp", group: "treatment")
        XCTAssertEqual(failures.allMessages.count, 3)
        XCTAssertTrue(failures.allMessages[0].contains("overrideFlag() needs the flags module"))
        XCTAssertTrue(failures.allMessages[2].contains("overrideExperiment() needs the experiments module"))
        XCTAssertEqual(rec.warnings(containing: "The call was ignored"), 3, "also logged at error")
    }

    func testOverridesWorkWhenTheirModuleIsConfigured() async {
        let failures = Recorder()
        MissingModule.setFailHandlerForTests { failures.message($0) }
        let c = client([FlagsModule(), ExperimentsModule()])
        await c.identify([:])
        await c.overrideFlag("f", false)
        await c.overrideExperiment("exp", group: "control", params: ["color": "red"])
        let f = await c.getFlag("f")
        let a = await c.universe("u").assign()
        XCTAssertFalse(f)
        XCTAssertEqual(a.group, "control")
        XCTAssertEqual(a.get("color", ""), "red")
        let snap = await c.overridesSnapshot()
        XCTAssertEqual(snap["flags"] as? [String: Bool], ["f": false])
        XCTAssertEqual(snap["experiments"] as? [String: String], ["exp": "control"])
        XCTAssertTrue(failures.allMessages.isEmpty)
    }
}
