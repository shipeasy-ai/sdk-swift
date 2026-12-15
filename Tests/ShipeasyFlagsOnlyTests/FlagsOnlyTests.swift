import XCTest
import ShipeasyCore
import ShipeasyFlags

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// This target depends on ShipeasyCore + ShipeasyFlags ONLY (Package.swift).
// That it compiles and reads a flag is the proof a flags-only app builds
// without the experiments, events, errors or i18n modules. CI also builds with
// `--explicit-target-dependency-import-check error`, so an import of any other
// module here (or in any target) fails the build.

final class FlagsOnlyTests: XCTestCase {
    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String] = []
        func add(_ p: String) { lock.lock(); paths.append(p); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return paths }
    }

    final class MemStore: AnonymousStore, @unchecked Sendable {
        private let lock = NSLock()
        private var map: [String: String] = [:]
        func get(_ key: String) -> String? { lock.lock(); defer { lock.unlock() }; return map[key] }
        func set(_ key: String, _ value: String) { lock.lock(); map[key] = value; lock.unlock() }
    }

    func testFlagsOnlyClientReadsAFlagOverOneEvaluate() async {
        let rec = Recorder()
        let transport: ShipeasyClient.Transport = { req in
            rec.add(req.url?.path ?? "")
            let body: [String: Any] = ["flags": ["new_checkout": true], "configs": ["limits": ["max": 3]], "killswitches": ["payments": true]]
            let data = try JSONSerialization.data(withJSONObject: body)
            return (data, HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let client = ShipeasyClient(
            clientKey: "pk", isNetworkEnabled: true, isTrackingEnabled: false,
            store: MemStore(), transport: transport, modules: [FlagsModule()]
        )
        XCTAssertTrue(client.hasModule("flags"))
        XCTAssertFalse(client.hasModule("experiments"))
        XCTAssertFalse(client.hasModule("errors"))

        await client.identify([:])
        let on = await client.getFlag("new_checkout")
        let ks = await client.getKillswitch("payments")
        let cfg = await client.getConfig("limits") as? [String: Any]
        XCTAssertTrue(on)
        XCTAssertTrue(ks)
        XCTAssertEqual(cfg?["max"] as? Int, 3)
        XCTAssertEqual(rec.all, ["/sdk/evaluate"])
    }

    /// Each client module target imports only what Package.swift lets it
    /// depend on: core imports no module, and no module imports another. Runs on
    /// both CI legs (plain `swift test`), next to the explicit-import check.
    func testModuleSourcesImportOnlyTheirAllowedDependencies() throws {
        let base = ["Foundation", "FoundationNetworking", "Darwin", "Glibc"]
        let allowed: [String: [String]] = [
            "ShipeasyCore": base,
            "ShipeasyRelease": base + ["ShipeasyCore"],
            "ShipeasyFlags": base + ["ShipeasyCore", "ShipeasyRelease"],
            "ShipeasyExperiments": base + ["ShipeasyCore", "ShipeasyRelease"],
            "ShipeasyEvents": base + ["ShipeasyCore"],
            "ShipeasyErrors": base + ["ShipeasyCore"],
            "ShipeasyI18n": base + ["ShipeasyCore"],
        ]
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let fm = FileManager.default
        for (target, ok) in allowed {
            let dir = root.appendingPathComponent("Sources/\(target)")
            let files = try fm.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".swift") }
            XCTAssertFalse(files.isEmpty, "\(target) has no sources")
            for file in files {
                let text = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
                for line in text.split(separator: "\n") {
                    let words = line.split(separator: " ").map(String.init)
                    guard let i = words.firstIndex(of: "import"), i + 1 < words.count,
                          words[..<i].allSatisfy({ $0.hasPrefix("@") || $0 == "public" || $0 == "package" || $0 == "internal" })
                    else { continue }
                    let module = words[i + 1]
                    XCTAssertTrue(ok.contains(module), "\(target)/\(file) imports \(module)")
                }
            }
        }
    }
}
