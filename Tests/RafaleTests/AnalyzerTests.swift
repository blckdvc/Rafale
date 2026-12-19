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

    /// An installer app as vendors ship them: an executable stub plus whatever it carries in Resources.
    private func installerApp(_ name: String, in folder: URL) throws -> URL {
        let installer = try app(name, id: "com.example.rafale.tests.installer", version: "1.0", in: folder)
        let resources = installer.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources.appendingPathComponent("en.lproj"),
                                                withIntermediateDirectories: true)
        return installer
    }

    private func diskImage(of src: URL, name: String) throws -> URL {
        let dmg = dir.appendingPathComponent(name + ".dmg")
        try run("/usr/bin/hdiutil", ["create", "-quiet", "-fs", "HFS+", "-srcfolder", src.path,
                                     "-volname", name, "-format", "UDZO", dmg.path])
        return dmg
    }

    func testDiskImageWithAnInstallerThatCarriesAPackage() throws {
        let src = dir.appendingPathComponent("map")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let installer = try installerApp("MAP-1.2.1-installer", in: src)
        let resources = installer.appendingPathComponent("Contents/Resources")
        let pkg = try componentPkg("com.example.rafale.tests.map", version: "1.2.1", name: "MAP.pkg")
        try FileManager.default.moveItem(at: pkg, to: resources.appendingPathComponent("MAP.pkg"))
        let uninstall = try componentPkg("com.example.rafale.tests.map.uninstall", version: "1.2.1", name: "Uninstall MAP.pkg")
        try FileManager.default.moveItem(at: uninstall, to: resources.appendingPathComponent("Uninstall MAP.pkg"))

        let r = Analyzer.analyze(url: try diskImage(of: src, name: "MAP"), kind: .dmg)
        XCTAssertEqual(r.state, .ready)
        XCTAssertEqual(r.payloads.map(\.relativePath), ["MAP-1.2.1-installer.app/Contents/Resources/MAP.pkg"],
                       "the package is installed directly and the uninstaller is left out")
        let p = try XCTUnwrap(r.payloads.first)
        XCTAssertEqual(p.kind, .pkg)
        XCTAssertEqual(p.identifier, "com.example.rafale.tests.map")
        XCTAssertEqual(p.version, "1.2.1")
        XCTAssertEqual(r.notes.count, 1, "the row says where the package came from")
    }

    func testDiskImageWithAnInstallerThatCarriesAnApp() throws {
        let src = dir.appendingPathComponent("tool")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let installer = try installerApp("Install Tool", in: src)
        let resources = installer.appendingPathComponent("Contents/Resources")
        _ = try app("Tool", id: "com.example.rafale.tests.carried", version: "2.0", in: resources)

        let r = Analyzer.analyze(url: try diskImage(of: src, name: "Tool"), kind: .dmg)
        XCTAssertEqual(r.state, .ready)
        let p = try XCTUnwrap(r.payloads.first)
        XCTAssertEqual(r.payloads.count, 1)
        XCTAssertEqual(p.kind, .app)
        XCTAssertEqual(p.relativePath, "Install Tool.app/Contents/Resources/Tool.app")
        XCTAssertEqual(p.destination, "/Applications/Tool.app")
        XCTAssertEqual(p.version, "2.0")
    }

    func testInstallerWithOnlyInternalHelpersStaysManual() throws {
        let installer = try installerApp("Setup Widget", in: dir)
        let resources = installer.appendingPathComponent("Contents/Resources")
        _ = try app("Downloader", id: "com.example.rafale.tests.a", version: "1.0", in: resources)
        _ = try app("Crash Reporter", id: "com.example.rafale.tests.b", version: "1.0", in: resources)
        // A helper outside Resources is never taken for the product.
        let helpers = installer.appendingPathComponent("Contents/Library/LoginItems")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        _ = try app("Widget", id: "com.example.rafale.tests.c", version: "1.0", in: helpers)
        XCTAssertNil(Analyzer.embedded(in: installer))
    }

    func testInstallerPrefersTheAppNamedAfterTheProduct() throws {
        let installer = try installerApp("Widget Pro 3.1 Installer", in: dir)
        let resources = installer.appendingPathComponent("Contents/Resources")
        _ = try app("Widget Pro", id: "com.example.rafale.tests.widget", version: "3.1", in: resources)
        _ = try app("Updater", id: "com.example.rafale.tests.updater", version: "1.0", in: resources)
        let found = try XCTUnwrap(Analyzer.embedded(in: installer))
        XCTAssertEqual(found.apps.map(\.lastPathComponent), ["Widget Pro.app"])
        XCTAssertTrue(found.pkgs.isEmpty)
    }

    func testDiskImageWithAnInstallBuilderInstaller() throws {
        let src = dir.appendingPathComponent("ob1")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let installer = try installerApp("MAP-1.2.1-installer", in: src)
        let info: NSDictionary = ["CFBundleIdentifier": "com.example.rafale.tests.ob1", "CFBundleName": "Oberheim OB-1",
                                  "CFBundleShortVersionString": "1.2.1", "CFBundleExecutable": "installbuilder.sh"]
        try info.write(to: installer.appendingPathComponent("Contents/Info.plist"))
        let launcher = installer.appendingPathComponent("Contents/MacOS/installbuilder.sh")
        try "#!/bin/sh\nexit 0\n".write(to: launcher, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcher.path)
        try Data("payload".utf8).write(to: installer.appendingPathComponent("Contents/Resources/osx-arm64.dat"))
        XCTAssertTrue(Analyzer.isInstallBuilder(installer))
        XCTAssertNil(Analyzer.embedded(in: installer), "its .dat files are nothing Rafale can install itself")

        let r = Analyzer.analyze(url: try diskImage(of: src, name: "OB1"), kind: .dmg)
        XCTAssertEqual(r.state, .ready, "run silently rather than by hand")
        let p = try XCTUnwrap(r.payloads.first)
        XCTAssertEqual(r.payloads.count, 1)
        XCTAssertEqual(p.kind, .installBuilder)
        XCTAssertEqual(p.relativePath, "MAP-1.2.1-installer.app")
        XCTAssertEqual(p.name, "Oberheim OB-1")
        XCTAssertEqual(p.version, "1.2.1")
        XCTAssertEqual(p.comparison, .unknown)
        XCTAssertEqual(Analyzer.installBuilderArguments, ["--mode", "unattended", "--unattendedmodeui", "none"])
    }

    /// Zips a bundle the way Audio Damage ships its plug-ins: one archive per format, the bundle at its root.
    private func pluginZip(_ bundle: String, id: String, version: String, as zipName: String, in folder: URL) throws {
        let stage = dir.appendingPathComponent("stage-\(UUID().uuidString)")
        let contents = stage.appendingPathComponent(bundle).appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        let info: NSDictionary = ["CFBundleIdentifier": id, "CFBundleShortVersionString": version, "CFBundleVersion": version]
        try info.write(to: contents.appendingPathComponent("Info.plist"))
        try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", stage.appendingPathComponent(bundle).path,
                                   folder.appendingPathComponent(zipName).path])
    }

    func testDiskImageOfInstallersThatCarryPluginZips() throws {
        let src = dir.appendingPathComponent("collection")
        let traverse = src.appendingPathComponent("Traverse")
        let replicant = src.appendingPathComponent("Replicant 3")
        try FileManager.default.createDirectory(at: traverse, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: replicant, withIntermediateDirectories: true)

        let installer = try installerApp("Traverse_Installer_v1", in: traverse)
        let resources = installer.appendingPathComponent("Contents/Resources")
        try pluginZip("Traverse.vst3", id: "com.example.rafale.tests.traverse.vst3", version: "1.0.9",
                      as: "vst3.zip", in: resources)
        try pluginZip("Traverse.component", id: "com.example.rafale.tests.traverse.au", version: "1.0.9",
                      as: "component.zip", in: resources)
        try pluginZip("Factory.txtbundle", id: "com.example.rafale.tests.presets", version: "1.0",
                      as: "presets.zip", in: resources)
        // The other installer keeps its plug-ins inside its executable: it stays a job by hand.
        _ = try installerApp("Replicant_3_Installer_v3", in: replicant)

        let found = try XCTUnwrap(Analyzer.embedded(in: installer))
        XCTAssertEqual(found.plugins.map(\.member), ["Traverse.component", "Traverse.vst3"])
        XCTAssertEqual(found.ignored, ["presets.zip"])

        let r = Analyzer.analyze(url: try diskImage(of: src, name: "Audio Damage"), kind: .dmg)
        XCTAssertEqual(r.state, .ready, "one folder per product is walked through")
        XCTAssertEqual(r.payloads.map(\.name), ["Traverse (AU)", "Traverse (VST3)"])
        XCTAssertEqual(r.payloads.map(\.kind), [.plugin, .plugin])
        XCTAssertEqual(r.payloads.map(\.destination), ["/Library/Audio/Plug-Ins/Components/Traverse.component",
                                                        "/Library/Audio/Plug-Ins/VST3/Traverse.vst3"])
        XCTAssertEqual(r.payloads.map(\.relativePath),
                       ["Traverse/Traverse_Installer_v1.app/Contents/Resources/component.zip",
                        "Traverse/Traverse_Installer_v1.app/Contents/Resources/vst3.zip"])
        XCTAssertEqual(r.payloads.map(\.archiveMember), ["Traverse.component", "Traverse.vst3"])
        XCTAssertEqual(r.payloads.map(\.version), ["1.0.9", "1.0.9"])
        XCTAssertEqual(r.payloads.map(\.identifier), ["com.example.rafale.tests.traverse.au",
                                                       "com.example.rafale.tests.traverse.vst3"])
        XCTAssertTrue(r.openWhenDone, "Replicant's installer is opened at the end of the batch")
        XCTAssertTrue(r.notes.contains { $0.contains("presets.zip") })
        XCTAssertTrue(r.notes.contains { $0.contains("Replicant_3_Installer_v3.app") })

        // One row per product in the queue.
        XCTAssertEqual(r.parts.map(\.name), ["Replicant 3", "Traverse"])
        let replicantPart = r.parts[0], traversePart = r.parts[1]
        if case .manual = replicantPart.state {} else { XCTFail("Replicant stays a job by hand") }
        XCTAssertTrue(replicantPart.payloads.isEmpty)
        XCTAssertEqual(traversePart.state, .ready)
        XCTAssertEqual(traversePart.payloads.map(\.name), ["Traverse (AU)", "Traverse (VST3)"])
        XCTAssertTrue(traversePart.notes.contains { $0.contains("presets.zip") })
        XCTAssertFalse(traversePart.notes.contains { $0.contains("Replicant") })

        let row = QueueItem(url: dir.appendingPathComponent("Audio Damage.dmg"), kind: .dmg)
        row.part = traversePart.name
        row.payloads = traversePart.payloads
        XCTAssertEqual(row.displayName, "Traverse", "the formats of one plug-in share its name")
    }

    func testDiskImageWithSeveralInstallersAtItsRoot() throws {
        let src = dir.appendingPathComponent("bundle")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        for name in ["Ascent", "Traverse"] {
            let installer = try installerApp("\(name)_Installer_v1", in: src)
            try pluginZip("\(name).vst3", id: "com.example.rafale.tests.\(name.lowercased())", version: "1.0",
                          as: "vst3.zip", in: installer.appendingPathComponent("Contents/Resources"))
        }
        _ = try installerApp("Replicant_3_Installer_v3", in: src)

        let r = Analyzer.analyze(url: try diskImage(of: src, name: "Several"), kind: .dmg)
        XCTAssertEqual(r.state, .ready)
        XCTAssertEqual(r.payloads.map(\.name), ["Ascent (VST3)", "Traverse (VST3)"], "every installer is used, not only the first")
        XCTAssertTrue(r.openWhenDone, "the one that needs a hand is opened at the end")
        XCTAssertTrue(r.notes.contains { $0.contains("Replicant_3_Installer_v3.app") })
    }

    func testPluginMembersOfAnArchiveListing() {
        let listing = """
        __MACOSX/
        __MACOSX/Foo.vst3/._Info.plist
        Foo.vst3/
        Foo.vst3/Contents/Info.plist
        Mac/Foo.clap/Contents/Info.plist
        Mac/Foo.aaxplugin/Contents/Info.plist
        Readme.pdf
        Presets/Init.fxp
        """
        XCTAssertEqual(Analyzer.pluginMembers(listing: listing), ["Foo.vst3", "Mac/Foo.clap", "Mac/Foo.aaxplugin"])
    }

    func testProductNameOfAnInstaller() {
        func name(_ s: String) -> String { Analyzer.productName(of: URL(fileURLWithPath: "/tmp/\(s).app")) }
        XCTAssertEqual(name("MAP-1.2.1-installer"), "map")
        XCTAssertEqual(name("Install Foo Pro"), "foo pro")
        XCTAssertEqual(name("Bar_Setup_v2"), "bar v")
    }

    func testMissingFile() {
        let r = Analyzer.analyze(url: dir.appendingPathComponent("gone.pkg"), kind: .pkg)
        if case .unsupported = r.state {} else { XCTFail("a missing file is unsupported") }
    }
}
