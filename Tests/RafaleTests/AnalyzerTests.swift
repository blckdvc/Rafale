import XCTest
@testable import Rafale

/// Builds real packages, archives and disk images with the macOS tools, then analyzes them.
final class AnalyzerTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("RafaleTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func run(_ tool: String, _ args: [String]) throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: tool), "\(tool) is not available")
        let r = Shell.run(tool, args)
        XCTAssertTrue(r.ok, "\(tool) \(args.joined(separator: " ")) failed: \(r.all)")
        if !r.ok { throw XCTSkip("\(tool) failed") }
    }

    /// A component package with no payload: only its PackageInfo matters to the analyzer.
    private func componentPkg(_ id: String, version: String, name: String) throws -> URL {
        let out = dir.appendingPathComponent(name)
        try run("/usr/bin/pkgbuild", ["--nopayload", "--identifier", id, "--version", version, out.path])
        return out
    }

    private func app(_ name: String, id: String, version: String, in folder: URL) throws -> URL {
        let app = folder.appendingPathComponent(name + ".app")
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        let info: NSDictionary = ["CFBundleIdentifier": id, "CFBundleShortVersionString": version,
                                  "CFBundleVersion": "42", "CFBundlePackageType": "APPL"]
        try info.write(to: contents.appendingPathComponent("Info.plist"))
        return app
    }

    func testComponentPackage() throws {
        let pkg = try componentPkg("com.example.rafale.tests.component", version: "1.2.3", name: "Component.pkg")
        let r = Analyzer.analyze(url: pkg, kind: .pkg)
        XCTAssertEqual(r.state, .ready)
        let p = try XCTUnwrap(r.payloads.first)
        XCTAssertEqual(p.kind, .pkg)
        XCTAssertEqual(p.identifier, "com.example.rafale.tests.component")
        XCTAssertEqual(p.version, "1.2.3")
        XCTAssertEqual(p.comparison, .new)
        XCTAssertEqual(p.trust, .unsigned)
        XCTAssertEqual(p.restart, .none)
        XCTAssertTrue(r.notes.isEmpty)
    }

    func testProductArchiveThatRequiresARestart() throws {
        let id = "com.example.rafale.tests.restart"
        let components = dir.appendingPathComponent("components")
        try FileManager.default.createDirectory(at: components, withIntermediateDirectories: true)
        try run("/usr/bin/pkgbuild", ["--nopayload", "--identifier", id, "--version", "4.5",
                                      components.appendingPathComponent("part.pkg").path])
        let distribution = dir.appendingPathComponent("Distribution.xml")
        try """
        <?xml version="1.0" encoding="utf-8"?>
        <installer-gui-script minSpecVersion="2">
            <title>Rafale Restart Test</title>
            <options customize="never" require-scripts="false"/>
            <choices-outline>
                <line choice="\(id)"/>
            </choices-outline>
            <choice id="\(id)" visible="false">
                <pkg-ref id="\(id)"/>
            </choice>
            <pkg-ref id="\(id)" version="4.5" onConclusion="RequireRestart">part.pkg</pkg-ref>
        </installer-gui-script>
        """.write(to: distribution, atomically: true, encoding: .utf8)
        let product = dir.appendingPathComponent("Product.pkg")
        try run("/usr/bin/productbuild", ["--distribution", distribution.path,
                                          "--package-path", components.path, product.path])

        let r = Analyzer.analyze(url: product, kind: .pkg)
        let p = try XCTUnwrap(r.payloads.first)
        XCTAssertEqual(p.name, "Rafale Restart Test")
        XCTAssertEqual(p.version, "4.5")
        XCTAssertEqual(p.packages.map(\.id), [id])
        XCTAssertEqual(p.restart, .restart)
        XCTAssertEqual(r.notes.count, 1, "the row should say a restart is needed")
    }

    func testZipWithAnAppInsideAFolder() throws {
        let src = dir.appendingPathComponent("Tool 3")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        _ = try app("Tool", id: "com.example.rafale.tests.tool", version: "3.0", in: src)
        _ = try app("Uninstall Tool", id: "com.example.rafale.tests.uninstall", version: "3.0", in: src)
        let zip = dir.appendingPathComponent("Tool.zip")
        try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", src.path, zip.path])

        let r = Analyzer.analyze(url: zip, kind: .zip)
        defer { r.workDir.map { try? FileManager.default.removeItem(at: $0) } }
        XCTAssertEqual(r.state, .ready)
        XCTAssertEqual(r.payloads.map(\.name), ["Tool"], "the uninstaller is left out")
        let p = try XCTUnwrap(r.payloads.first)
        XCTAssertEqual(p.kind, .app)
        XCTAssertEqual(p.relativePath, "Tool 3/Tool.app")
        XCTAssertEqual(p.version, "3.0")
        XCTAssertEqual(p.destination, "/Applications/Tool.app")
        XCTAssertEqual(p.comparison, .new)
    }

    func testZipWithNothingInstallable() throws {
        let src = dir.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try "hello".write(to: src.appendingPathComponent("readme.txt"), atomically: true, encoding: .utf8)
        let zip = dir.appendingPathComponent("docs.zip")
        try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", src.path, zip.path])
        if case .unsupported = Analyzer.analyze(url: zip, kind: .zip).state {} else {
            XCTFail("an archive without an app or a package is not installable")
        }
    }

    func testDiskImageWithAnInteractiveInstaller() throws {
        let src = dir.appendingPathComponent("image")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        _ = try app("Install Something", id: "com.example.rafale.tests.installer", version: "1.0", in: src)
        let dmg = dir.appendingPathComponent("Something.dmg")
        try run("/usr/bin/hdiutil", ["create", "-quiet", "-fs", "HFS+", "-srcfolder", src.path,
                                     "-volname", "Something", "-format", "UDZO", dmg.path])

        let r = Analyzer.analyze(url: dmg, kind: .dmg)
        if case .manual = r.state {} else { XCTFail("expected an installer to open by hand, got \(r.state)") }
        XCTAssertTrue(r.payloads.isEmpty)
    }

    func testMissingFile() {
        let r = Analyzer.analyze(url: dir.appendingPathComponent("gone.pkg"), kind: .pkg)
        if case .unsupported = r.state {} else { XCTFail("a missing file is unsupported") }
    }
}
