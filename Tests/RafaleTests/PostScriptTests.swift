import XCTest
@testable import Rafale

final class PostScriptTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("RafaleTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    @discardableResult
    private func file(_ path: String, _ text: String = "") throws -> URL {
        let u = dir.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: u, atomically: true, encoding: .utf8)
        return u
    }

    // MARK: Pairing names

    func testPairingNameDropsExtensionAndPostinstallSuffix() {
        XCTAssertEqual(PostScript.pairingName(URL(fileURLWithPath: "/x/Tool 2.0.sh")), "tool 2.0")
        XCTAssertEqual(PostScript.pairingName(URL(fileURLWithPath: "/x/Tool 2.0.postinstall.py")), "tool 2.0")
        XCTAssertEqual(PostScript.pairingName(URL(fileURLWithPath: "/x/Tool-post-install.zsh")), "tool")
        XCTAssertEqual(PostScript.pairingName(URL(fileURLWithPath: "/x/setup")), "setup")
    }

    func testNamesakeMatchesInstallerNameCaseInsensitively() {
        let installer = URL(fileURLWithPath: "/x/Tool 2.0.dmg")
        XCTAssertTrue(PostScript.isNamesake(URL(fileURLWithPath: "/x/tool 2.0.sh"), of: installer))
        XCTAssertTrue(PostScript.isNamesake(URL(fileURLWithPath: "/x/Tool 2.0_postinstall.py"), of: installer))
        XCTAssertFalse(PostScript.isNamesake(URL(fileURLWithPath: "/x/Other.sh"), of: installer))
    }

    // MARK: Picking a script in a dropped folder

    func testPickPrefersNamesakeThenPostThenFirst() {
        let root = "/drop"
        let installer = URL(fileURLWithPath: "/drop/apps/Tool.dmg")
        let a = URL(fileURLWithPath: "/drop/apps/a.sh")
        let post = URL(fileURLWithPath: "/drop/apps/post.sh")
        let named = URL(fileURLWithPath: "/drop/apps/Tool.sh")

        XCTAssertEqual(PostScript.pick(for: installer, among: ["/drop/apps": [a, post, named]], root: root), named)
        XCTAssertEqual(PostScript.pick(for: installer, among: ["/drop/apps": [post, a]], root: root), post)
        XCTAssertEqual(PostScript.pick(for: installer, among: ["/drop/apps": [URL(fileURLWithPath: "/drop/apps/b.sh"), a]],
                                       root: root), a)
    }

    func testPickWalksUpToNearestParentButNotAboveRoot() {
        let installer = URL(fileURLWithPath: "/drop/apps/sub/Tool.pkg")
        let parent = URL(fileURLWithPath: "/drop/setup.sh")
        let outside = URL(fileURLWithPath: "/elsewhere.sh")
        XCTAssertEqual(PostScript.pick(for: installer, among: ["/drop": [parent]], root: "/drop"), parent)
        XCTAssertNil(PostScript.pick(for: installer, among: ["/": [outside]], root: "/drop"))
    }

    // MARK: Recognizing and running scripts

    func testIsScriptByExtensionOrShebang() throws {
        XCTAssertTrue(PostScript.isScript(URL(fileURLWithPath: "/nowhere/x.command")))
        XCTAssertFalse(PostScript.isScript(URL(fileURLWithPath: "/nowhere/x.txt")))
        XCTAssertTrue(PostScript.isScript(try file("configure", "#!/bin/sh\necho hi\n")))
        XCTAssertFalse(PostScript.isScript(try file("README", "hello\n")))
    }

    func testInterpreterUsesShebangWhenToolExistsElseExtension() throws {
        XCTAssertEqual(PostScript.interpreter(for: try file("a.sh", "#!/bin/zsh -e\n")), ["/bin/zsh", "-e"])
        XCTAssertEqual(PostScript.interpreter(for: try file("b.sh", "#!/no/such/tool\n")), ["/bin/bash"])
        XCTAssertEqual(PostScript.interpreter(for: try file("c.py", "print(1)\n")), ["/usr/bin/env", "python3"])
        XCTAssertEqual(PostScript.interpreter(for: try file("d.zsh", "echo\n")), ["/bin/zsh"])
    }

    func testLanguageNames() {
        XCTAssertEqual(PostScript.language(["/usr/bin/env", "python3"]), "Python")
        XCTAssertEqual(PostScript.language(["/usr/bin/env", "-S", "FOO=1", "bash"]), "Bash")
        XCTAssertEqual(PostScript.language(["/bin/zsh"]), "zsh")
        XCTAssertEqual(PostScript.language(["/bin/sh"]), "Shell")
        XCTAssertEqual(PostScript.language(["/usr/bin/ruby"]), "ruby")
        XCTAssertEqual(PostScript.language([]), "Script")
    }

    func testNamesakeFindsScriptNextToInstaller() throws {
        let installer = try file("Tool 2.0.dmg")
        XCTAssertNil(PostScript.namesake(of: installer))
        let script = try file("Tool 2.0.postinstall.py", "print(1)\n")
        XCTAssertEqual(PostScript.namesake(of: installer)?.lastPathComponent, script.lastPathComponent)
    }

    // MARK: Arguments

    func testWordsSplitsLikeAShellWithoutExpanding() {
        XCTAssertEqual(PostScript.words(#"--team studio "two words""#), ["--team", "studio", "two words"])
        XCTAssertEqual(PostScript.words(#"'$HOME' a\ b "" end"#), ["$HOME", "a b", "", "end"])
        XCTAssertEqual(PostScript.words("  spaced   out  "), ["spaced", "out"])
        XCTAssertEqual(PostScript.words(""), [])
    }

    func testCommandRunsFromScriptFolderWithContext() throws {
        let script = try file("dir with space/run.sh", "#!/bin/sh\n")
        let cmd = PostScript.command(for: script, installed: [], arguments: ["it's"], root: true)
        XCTAssertTrue(cmd.hasPrefix("cd " + shellQuote(script.deletingLastPathComponent().path) + " && "))
        XCTAssertTrue(cmd.contains(shellQuote("RAFALE_USER=" + NSUserName())))
        XCTAssertTrue(cmd.contains("SUDO_UID="))
        XCTAssertTrue(cmd.hasSuffix(shellQuote(script.path) + " " + shellQuote("it's")))
        XCTAssertFalse(PostScript.command(for: script, installed: []).contains("SUDO_UID="))
    }

    func testCommandTellsTheScriptItsContext() throws {
        let script = try file("run.sh", "#!/bin/sh\n")
        XCTAssertTrue(PostScript.command(for: script, installed: [], root: true).contains(shellQuote("RAFALE_RUN=root")))
        XCTAssertTrue(PostScript.command(for: script, installed: [], root: false).contains(shellQuote("RAFALE_RUN=user")))
    }

    // MARK: Several runs of one script

    func testRootRunsComeFirstAndKeepTheirOrder() {
        let list = [ScriptInvocation(root: false, arguments: "u1"), ScriptInvocation(root: true, arguments: "r1"),
                    ScriptInvocation(root: false, arguments: "u2"), ScriptInvocation(root: true, arguments: "r2")]
        XCTAssertEqual(PostScript.ordered(list).map(\.arguments), ["r1", "r2", "u1", "u2"])
    }

    func testOldSettingsBecomeOneRunEach() {
        let runs = PostScript.migrate(userScripts: ["/a.sh", "/b.sh"],
                                      scriptArgs: ["/a.sh": "--x", "/c.sh": "--y", "/d.sh": ""])
        XCTAssertEqual(runs["/a.sh"], [ScriptInvocation(root: false, arguments: "--x")])
        XCTAssertEqual(runs["/b.sh"], [ScriptInvocation(root: false, arguments: "")])
        XCTAssertEqual(runs["/c.sh"], [ScriptInvocation(root: true, arguments: "--y")])
        XCTAssertNil(runs["/d.sh"], "a script left at the default needs no entry")
    }

    func testInvocationsSurviveJSON() throws {
        let runs = ["/a.sh": [ScriptInvocation(root: true, arguments: "--sys"), ScriptInvocation(root: false, arguments: "--prefs")]]
        let back = try JSONDecoder().decode([String: [ScriptInvocation]].self, from: JSONEncoder().encode(runs))
        XCTAssertEqual(back, runs)
    }

    func testShellQuoteSurvivesTheShell() {
        let tricky = #"a 'b' "c" $d `e`"#
        let r = Shell.run("/bin/sh", ["-c", "printf %s " + shellQuote(tricky)])
        XCTAssertEqual(r.out, tricky)
    }
}
