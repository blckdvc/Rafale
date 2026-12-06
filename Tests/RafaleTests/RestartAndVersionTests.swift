import XCTest
@testable import Rafale

final class VersionTests: XCTestCase {
    func testCompareVersionsIsNumeric() {
        XCTAssertEqual(compareVersions("1.10", "1.9"), .orderedDescending)
        XCTAssertEqual(compareVersions("2.0", "2.0"), .orderedSame)
        XCTAssertEqual(compareVersions("3.1.2", "3.2"), .orderedAscending)
    }

    func testItemComparisonPrefersUpdateThenNew() {
        let item = QueueItem(url: URL(fileURLWithPath: "/nowhere/x.dmg"), kind: .dmg)
        XCTAssertEqual(item.comparison, .unknown)
        var a = Payload(kind: .app, relativePath: "A.app", name: "A"); a.comparison = .same
        var b = Payload(kind: .app, relativePath: "B.app", name: "B"); b.comparison = .new
        item.payloads = [a, b]
        XCTAssertEqual(item.comparison, .new)
        b.comparison = .update
        item.payloads = [a, b]
        XCTAssertEqual(item.comparison, .update)
        item.payloads = [a]
        XCTAssertEqual(item.comparison, .same)
    }

    func testSourceKindFromExtension() {
        XCTAssertEqual(SourceKind.of(URL(fileURLWithPath: "/x/A.PKG")), .pkg)
        XCTAssertEqual(SourceKind.of(URL(fileURLWithPath: "/x/A.mpkg")), .pkg)
        XCTAssertEqual(SourceKind.of(URL(fileURLWithPath: "/x/A.dmg")), .dmg)
        XCTAssertEqual(SourceKind.of(URL(fileURLWithPath: "/x/A.zip")), .zip)
        XCTAssertNil(SourceKind.of(URL(fileURLWithPath: "/x/A.tar.gz")))
    }
}

final class RestartTests: XCTestCase {
    func testDeclaredValues() {
        XCTAssertEqual(RestartAction(declared: "RequireRestart"), .restart)
        XCTAssertEqual(RestartAction(declared: "RecommendRestart"), .restart)
        XCTAssertEqual(RestartAction(declared: "RequireShutdown"), .shutdown)
        XCTAssertEqual(RestartAction(declared: "RequireLogout"), .logout)
        XCTAssertEqual(RestartAction(declared: "restart"), .restart)
        XCTAssertEqual(RestartAction(declared: "None"), .none)
        XCTAssertEqual(RestartAction(declared: ""), .none)
        XCTAssertTrue(RestartAction.logout < .restart && RestartAction.restart < .shutdown)
    }

    func testInstallerOutput() {
        XCTAssertEqual(RestartAction(installerLine: "installer: The install requires restarting now."), .restart)
        XCTAssertEqual(RestartAction(installerLine: "installer: The upgrade was successful."), .none)
    }

    func testDistributionKeepsHeaviestNestedOnConclusion() throws {
        let xml = """
        <installer-gui-script minSpecVersion="2">
          <choice id="a"><pkg-ref id="one" onConclusion="RequireLogout"/></choice>
          <choice id="b"><pkg-ref id="two" onConclusion="RequireRestart"/></choice>
          <pkg-ref id="three" version="1.0">three.pkg</pkg-ref>
        </installer-gui-script>
        """
        let root = try XCTUnwrap(XMLDocument(xmlString: xml).rootElement())
        XCTAssertEqual(Analyzer.restartAction(distribution: root), .restart)

        let plain = try XCTUnwrap(XMLDocument(xmlString: "<installer-gui-script><pkg-ref id=\"x\"/></installer-gui-script>")
            .rootElement())
        XCTAssertEqual(Analyzer.restartAction(distribution: plain), .none)
    }

    func testPackageInfoPostinstallAction() throws {
        let root = try XCTUnwrap(XMLDocument(xmlString:
            #"<pkg-info identifier="x" version="1" postinstall-action="restart"/>"#).rootElement())
        XCTAssertEqual(Analyzer.restartAction(packageInfo: root), .restart)
        let none = try XCTUnwrap(XMLDocument(xmlString: #"<pkg-info identifier="x" version="1"/>"#).rootElement())
        XCTAssertEqual(Analyzer.restartAction(packageInfo: none), .none)
    }

    func testItemTakesHeaviestPayloadAction() {
        let item = QueueItem(url: URL(fileURLWithPath: "/nowhere/x.dmg"), kind: .dmg)
        var a = Payload(kind: .pkg, relativePath: "a.pkg", name: "a"); a.restart = .logout
        var b = Payload(kind: .pkg, relativePath: "b.pkg", name: "b"); b.restart = .restart
        item.payloads = [a, b]
        XCTAssertEqual(item.restart, .restart)
    }

    func testAppleEventCodes() {
        XCTAssertEqual(Restart.fourCC("aevt"), 0x6165_7674)
        XCTAssertEqual(Restart.eventID(for: .restart), 0x7265_7374)
        XCTAssertEqual(Restart.eventID(for: .shutdown), 0x7368_7574)
        XCTAssertEqual(Restart.eventID(for: .logout), 0x726C_676F)
        XCTAssertNil(Restart.eventID(for: .none))
    }
}
