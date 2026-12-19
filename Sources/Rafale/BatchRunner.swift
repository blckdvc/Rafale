import AppKit
import Foundation

/// Exécute un lot : copie les apps avec les droits de l'utilisateur, puis regroupe tout ce
/// qui exige root (paquets, apps protégées) dans un seul script, donc une seule demande de
/// mot de passe pour tout le lot.
@MainActor
final class BatchRunner {
    struct Outcome {
        var done = 0
        var failed = 0
        var skipped = 0
        var scripts = 0
        var scriptsFailed = 0
        /// Ce que les paquets installés demandent pour finir : fermer la session, redémarrer…
        var restart: RestartAction = .none
    }

    private struct RootStep {
        let item: QueueItem
        let payloadID: UUID
        let label: String
        let command: String
        /// Étape de script : s'exécute seulement si les étapes `requires` ont réussi.
        var script: ScriptRun?
        /// Laquelle des exécutions du script.
        var invocation = 0
        var requires: [Int] = []
    }

    /// Un script et les installeurs du lot qui le portent : ses exécutions tournent une seule
    /// fois pour tous, dans l'ordre, et chacune attend que les précédentes aient réussi.
    private final class ScriptRun {
        let url: URL
        var items: [QueueItem]
        private(set) var invocations: [ScriptInvocation] = []
        private(set) var states: [ScriptState] = []

        init(url: URL, items: [QueueItem]) {
            self.url = url
            self.items = items
        }

        func start(_ list: [ScriptInvocation]) {
            invocations = list
            states = Array(repeating: .waiting, count: list.count)
            publish()
        }

        func set(_ i: Int, _ state: ScriptState) {
            states[i] = state
            publish()
        }

        /// État d'ensemble, celui qu'affichent les installeurs : un échec l'emporte, puis ce qui tourne.
        var state: ScriptState {
            if let failure = states.first(where: { if case .failed = $0 { return true } else { return false } }) {
                return failure
            }
            if states.contains(.running) { return .running }
            if states.allSatisfy({ $0 == .waiting }) { return .waiting }
            if states.allSatisfy({ $0 == .done }) { return .done }
            return states.contains(.waiting) ? .running : .skipped
        }

        private func publish() {
            let s = state
            items.forEach { $0.scriptState = s }
        }

        func log(_ text: String) { items.forEach { $0.scriptLog += text } }

        private func who(_ i: Int) -> String { invocations[i].root ? "root" : L("utilisateur") }

        /// « root : --option » ou « utilisateur : --option ».
        private func title(_ i: Int) -> String {
            invocations[i].arguments.isEmpty ? who(i) : L("%@ : %@", who(i), invocations[i].arguments)
        }

        /// En-tête dans la sortie quand le script tourne plusieurs fois.
        func announce(_ i: Int) {
            guard invocations.count > 1 else { return }
            let before = items.first?.scriptLog ?? ""
            log((before.isEmpty || before.hasSuffix("\n\n") ? "" : "\n") + "▸ " + title(i) + "\n")
        }

        /// Échec d'une exécution ; quand il y en a plusieurs, le message dit laquelle.
        func failure(_ i: Int, _ message: String) -> ScriptState {
            invocations.count > 1 ? .failed(L("%@ : %@", who(i), message)) : .failed(message)
        }

        /// Tous ses installeurs doivent avoir abouti (ou attendre encore l'étape root).
        func blocked() -> Bool {
            guard let culprit = items.first(where: { $0.state != .done && $0.state != .waiting }) else { return false }
            log(L("« %@ » n'a pas été installé : script non exécuté.", culprit.displayName) + "\n")
            states = states.map { _ in .skipped }
            publish()
            return true
        }
    }

    private enum CopyResult {
        case ok
        case needsRoot
        case error(String)
    }

    private let stopFlag = Scratch.base.appendingPathComponent("stop-\(UUID().uuidString.prefix(8))")
    private(set) var stopping = false
    /// Redémarrages annoncés par `installer` pendant le lot, par élément.
    private var announced: [ObjectIdentifier: RestartAction] = [:]

    /// Laisse l'opération en cours se terminer, puis n'en lance plus d'autre.
    func stop() {
        stopping = true
        FileManager.default.createFile(atPath: stopFlag.path, contents: nil)
    }

    private func bg<T>(_ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async { c.resume(returning: work()) }
        }
    }

    func run(_ items: [QueueItem], manual: [QueueItem], quitRunningApps: Bool, trashSources: Bool,
             scriptRuns: [String: [ScriptInvocation]]) async -> Outcome {
        func command(_ run: ScriptRun, _ i: Int) -> String {
            let invocation = run.invocations[i]
            return PostScript.command(for: run.url, installed: run.items,
                                      arguments: PostScript.words(invocation.arguments), root: invocation.root)
        }

        // Les lignes tirées d'une même image partagent un seul montage.
        var containers: [String: Container] = [:]
        var steps: [RootStep] = []
        items.forEach { $0.state = .waiting; $0.log = "" }

        var runs: [ScriptRun] = []
        for item in items {
            item.scriptLog = ""
            guard let url = item.script else { continue }
            if let run = runs.first(where: { $0.url == url }) { run.items.append(item) }
            else { runs.append(ScriptRun(url: url, items: [item])) }
        }
        for run in runs {
            run.start(PostScript.ordered(scriptRuns[run.url.path] ?? PostScript.defaultInvocations))
        }

        for item in items {
            if stopping { item.state = .skipped; continue }
            item.state = .running(-1, L("Ouverture…"))
            let key = item.url.standardizedFileURL.path
            var opened = containers[key]
            if opened == nil {
                opened = await bg({ Container.open(item) })
                containers[key] = opened
            }
            guard let c = opened else {
                item.state = .failed(L("Impossible d'ouvrir le fichier"))
                continue
            }
            var failure: String?
            var needsRoot = false

            for p in item.payloads where failure == nil {
                let src = c.root.appendingPathComponent(p.relativePath)
                switch p.kind {
                case .pkg:
                    let untrusted = p.trust.ok ? "" : "-allowUntrusted "
                    steps.append(RootStep(item: item, payloadID: p.id, label: p.name, command:
                        "/usr/sbin/installer -verboseR \(untrusted)-pkg \(shellQuote(src.path)) -target /"))
                    needsRoot = true
                case .installBuilder:
                    // stdin fermé : une question posée malgré tout échoue au lieu d'attendre.
                    // Au bout de 30 minutes, perl coupe un installeur resté bloqué sur une fenêtre.
                    let launcher = Analyzer.installBuilderLauncher(src).path
                    let args = Analyzer.installBuilderArguments.joined(separator: " ")
                    steps.append(RootStep(item: item, payloadID: p.id, label: p.name, command:
                        "/usr/bin/perl -e 'alarm 1800; exec @ARGV' \(shellQuote(launcher)) \(args) < /dev/null"))
                    needsRoot = true
                case .app, .plugin:
                    var src = src
                    if p.kind == .app, !p.identifier.isEmpty, !(await quit(p.identifier, allowed: quitRunningApps)) {
                        failure = L("App ouverte : quittez-la puis relancez")
                        break
                    }
                    if p.kind == .plugin {
                        item.state = .running(-1, L("Extraction de %@…", p.name))
                        let zip = src, member = p.archiveMember
                        guard let bundle = await bg({ Self.extract(member, from: zip) }) else {
                            failure = L("Archive illisible")
                            break
                        }
                        src = bundle
                    }
                    item.state = .running(-1, L("Copie de %@…", p.name))
                    let dest = URL(fileURLWithPath: p.destination)
                    switch await bg({ Self.copyApp(src, to: dest) }) {
                    case .ok:
                        item.log += L("Copié dans %@", p.destination) + "\n"
                    case .needsRoot:
                        let tmp = Self.staging(for: dest).path
                        steps.append(RootStep(item: item, payloadID: p.id, label: p.name, command:
                            "/usr/bin/ditto \(shellQuote(src.path)) \(shellQuote(tmp)) && /bin/rm -rf \(shellQuote(dest.path))"
                            + " && /bin/mv \(shellQuote(tmp)) \(shellQuote(dest.path))"
                            + " && /usr/sbin/chown -R \(getuid()):\(getgid()) \(shellQuote(dest.path))"))
                        needsRoot = true
                    case .error(let message):
                        failure = message
                    }
                }
            }

            if let failure {
                steps.removeAll { $0.item === item }
                item.state = .failed(failure)
            } else {
                item.state = needsRoot ? .waiting : .done
            }
        }

        // Scripts en administrateur : dans le même script root, donc la même demande de mot de passe.
        // Chaque exécution root attend les installations du script et l'exécution précédente.
        for run in runs where !stopping {
            let roots = run.invocations.indices.filter { run.invocations[$0].root }
            if roots.isEmpty || run.blocked() { continue }
            let installs = steps.indices.filter { i in
                steps[i].script == nil && run.items.contains { $0 === steps[i].item }
            }
            var previous: [Int] = []
            for i in roots {
                steps.append(RootStep(item: run.items[0], payloadID: run.items[0].id, label: run.url.lastPathComponent,
                                      command: command(run, i), script: run, invocation: i,
                                      requires: installs + previous))
                previous = [steps.count - 1]
            }
        }

        if !steps.isEmpty {
            if stopping {
                steps.filter { $0.script == nil }.forEach { $0.item.state = .skipped }
            } else {
                await runAsRoot(steps)
            }
        }

        let all = Array(containers.values)
        await bg { all.forEach { $0.close() } }

        // Exécutions en utilisateur, après celles en root, si tout ce qui précède a réussi.
        for run in runs where !stopping {
            let users = run.invocations.indices.filter { !run.invocations[$0].root }
            guard let first = users.first, run.states[first] == .waiting, !run.blocked() else { continue }
            for i in users {
                if stopping || run.states[..<i].contains(where: { $0 != .done }) { break }
                run.announce(i)
                run.set(i, .running)
                let before = run.items.first?.scriptLog ?? ""
                let (status, output) = await runStreaming(command(run, i), into: run)
                run.items.forEach { $0.scriptLog = before + output }
                run.set(i, status == 0 ? .done
                        : run.failure(i, Self.lastLine(output) ?? L("Échec (code %d)", Int(status))))
            }
        }

        var outcome = Outcome()
        for run in runs {
            for i in run.states.indices {
                switch run.states[i] {
                case .done: outcome.scripts += 1
                case .failed: outcome.scriptsFailed += 1
                default: run.set(i, .skipped)
                }
            }
        }
        for item in items {
            switch item.state {
            case .done:
                outcome.done += 1
                outcome.restart = max(outcome.restart, item.restart, announced[ObjectIdentifier(item)] ?? .none)
                for i in item.payloads.indices {
                    item.payloads[i].installedVersion = item.payloads[i].version
                    item.payloads[i].comparison = .same
                }
                // Une image découpée en plusieurs lignes ne part que si toutes viennent d'être installées.
                let done = items.filter { $0.url == item.url && $0.state == .done }
                if trashSources, done.count >= item.siblings, done.last === item {
                    try? FileManager.default.trashItem(at: item.url, resultingItemURL: nil)
                }
            case .failed:
                outcome.failed += 1
            default:
                item.state = .skipped
                outcome.skipped += 1
            }
        }
        // Les installeurs interactifs ne s'automatisent pas : on les ouvre, à l'utilisateur de jouer.
        // Un installeur InstallBuilder qui a refusé le mode silencieux suit le même chemin.
        let refusedSilent = items.filter { item in
            if case .failed = item.state { return item.payloads.contains { $0.kind == .installBuilder } }
            return false
        }
        refusedSilent.forEach { $0.log += L("Mode silencieux refusé : installeur ouvert pour finir à la main.") + "\n" }
        let partlyManual = items.filter { $0.openWhenDone && $0.state == .done }
        if !stopping { (manual + refusedSilent + partlyManual).forEach { NSWorkspace.shared.open($0.url) } }
        try? FileManager.default.removeItem(at: stopFlag)
        return outcome
    }

    // MARK: Scripts

    nonisolated private static func lastLine(_ text: String) -> String? {
        text.split(separator: "\n").last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.map(String.init)
    }

    /// Exécute une ligne de shell et recopie sa sortie dans les détails au fil de l'eau.
    private func runStreaming(_ command: String, into run: ScriptRun) async -> (Int32, String) {
        await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/sh")
                p.arguments = ["-c", command]
                let pipe = Pipe()
                p.standardOutput = pipe
                p.standardError = pipe
                p.standardInput = FileHandle.nullDevice
                do { try p.run() } catch {
                    c.resume(returning: (-1, error.localizedDescription + "\n"))
                    return
                }
                var all = ""
                while true {
                    let data = pipe.fileHandleForReading.availableData
                    if data.isEmpty { break }
                    let text = String(decoding: data, as: UTF8.self)
                    all += text
                    DispatchQueue.main.async { run.log(text) }
                }
                p.waitUntilExit()
                c.resume(returning: (p.terminationStatus, all))
            }
        }
    }

    // MARK: Apps en cours d'exécution

    private func quit(_ bundleID: String, allowed: Bool) async -> Bool {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        guard !running.isEmpty else { return true }
        guard allowed else { return false }
        running.forEach { $0.terminate() }
        for _ in 0..<40 {
            if running.allSatisfy(\.isTerminated) { return true }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return running.allSatisfy(\.isTerminated)
    }

    // MARK: Copie d'une app

    /// Extrait un plug-in de son zip dans le dossier de travail ; nil si l'archive est illisible.
    nonisolated private static func extract(_ member: String, from zip: URL) -> URL? {
        let dir = Scratch.make("plugin")
        guard Shell.run("/usr/bin/ditto", ["-x", "-k", zip.path, dir.path]).ok else { return nil }
        let bundle = dir.appendingPathComponent(member)
        return FileManager.default.fileExists(atPath: bundle.path) ? bundle : nil
    }

    nonisolated private static func staging(for dest: URL) -> URL {
        dest.deletingLastPathComponent().appendingPathComponent("." + dest.lastPathComponent + ".rafale")
    }

    /// Copie à côté de la destination puis bascule, pour ne jamais laisser une app à moitié écrite.
    nonisolated private static func copyApp(_ src: URL, to dest: URL) -> CopyResult {
        let fm = FileManager.default
        let tmp = staging(for: dest)
        try? fm.removeItem(at: tmp)
        let r = Shell.run("/usr/bin/ditto", [src.path, tmp.path])
        guard r.ok else {
            try? fm.removeItem(at: tmp)
            if !fm.isWritableFile(atPath: dest.deletingLastPathComponent().path) { return .needsRoot }
            return .error(r.err.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if fm.fileExists(atPath: dest.path) {
            do { try fm.removeItem(at: dest) } catch {
                try? fm.removeItem(at: tmp)
                return .needsRoot
            }
        }
        do { try fm.moveItem(at: tmp, to: dest) } catch {
            try? fm.removeItem(at: tmp)
            return .error(error.localizedDescription)
        }
        return .ok
    }

    // MARK: Étapes root

    private func runAsRoot(_ steps: [RootStep]) async {
        let dir = Scratch.make("batch")
        let log = dir.appendingPathComponent("log.txt")
        let script = dir.appendingPathComponent("batch.sh")
        FileManager.default.createFile(atPath: log.path, contents: nil)

        var sh = "#!/bin/sh\nLOG=\(shellQuote(log.path))\nSTOP=\(shellQuote(stopFlag.path))\n"
        for (i, step) in steps.enumerated() {
            let unmet = step.requires.map { " || [ \"$R\($0)\" != 0 ]" }.joined()
            sh += """
            if [ -e "$STOP" ]\(unmet); then echo "@@END \(i) 130" >> "$LOG"; else
            echo "@@BEGIN \(i)" >> "$LOG"
            ( \(step.command) ) >> "$LOG" 2>&1
            R\(i)=$?
            echo "@@END \(i) $R\(i)" >> "$LOG"
            fi

            """
        }
        try? sh.write(to: script, atomically: true, encoding: .utf8)

        // Le texte de la demande de mot de passe dit ce qui va tourner en root.
        let scripts = steps.filter { $0.script != nil }.count, installs = steps.count - scripts
        var what: [String] = []
        if installs > 0 { what.append(L("installer %d élément(s)", installs)) }
        if scripts > 0 { what.append(L("exécuter %d script(s) post-install", scripts)) }
        let prompt = L("Rafale a besoin des droits administrateur pour %@.", what.joined(separator: L(" et ")))
        let source = "do shell script \"/bin/sh \(shellQuote(script.path))\" with prompt \""
            + prompt.replacingOccurrences(of: "\"", with: "'") + "\" with administrator privileges"

        var remaining: [ObjectIdentifier: Int] = [:]
        var failures: [ObjectIdentifier: String] = [:]
        var skipped = Set<ObjectIdentifier>()
        steps.filter { $0.script == nil }.forEach { remaining[ObjectIdentifier($0.item), default: 0] += 1 }

        var finished = false
        var result = ShellResult(status: -1, out: "", err: "")
        Task.detached {
            let r = Shell.run("/usr/bin/osascript", ["-e", source])
            await MainActor.run { result = r; finished = true }
        }

        var offset: UInt64 = 0
        var partial = ""
        var current: Int?
        var lastLine = ""

        func consume() {
            guard let h = try? FileHandle(forReadingFrom: log) else { return }
            defer { try? h.close() }
            try? h.seek(toOffset: offset)
            let data = h.readDataToEndOfFile()
            guard !data.isEmpty else { return }
            offset += UInt64(data.count)
            partial += String(decoding: data, as: UTF8.self)
            var lines = partial.components(separatedBy: "\n")
            partial = lines.removeLast()

            for line in lines {
                if line.hasPrefix("@@BEGIN ") {
                    current = Int(line.dropFirst(8))
                    lastLine = ""
                    if let i = current {
                        if let run = steps[i].script {
                            run.announce(steps[i].invocation)
                            run.set(steps[i].invocation, .running)
                        }
                        else { steps[i].item.state = .running(0, steps[i].label) }
                    }
                } else if line.hasPrefix("@@END ") {
                    let parts = line.split(separator: " ")
                    guard parts.count == 3, let i = Int(parts[1]), let code = Int(parts[2]) else { continue }
                    if let run = steps[i].script {
                        run.set(steps[i].invocation, code == 0 ? .done : code == 130 ? .skipped
                            : run.failure(steps[i].invocation, lastLine.isEmpty ? L("Échec (code %d)", code) : lastLine))
                        current = nil
                        continue
                    }
                    let key = ObjectIdentifier(steps[i].item)
                    if code == 130 {
                        skipped.insert(key)
                    } else if code != 0 {
                        failures[key] = lastLine.isEmpty ? L("Échec (code %d)", code) : lastLine
                    }
                    remaining[key, default: 1] -= 1
                    if remaining[key] == 0 {
                        if let f = failures[key] { steps[i].item.state = .failed(f) }
                        else if skipped.contains(key) { steps[i].item.state = .skipped }
                        else { steps[i].item.state = .done }
                    }
                    current = nil
                } else if let i = current, let run = steps[i].script {
                    if !line.isEmpty { lastLine = line }
                    run.log(line + "\n")
                } else if let i = current {
                    let item = steps[i].item
                    if line.hasPrefix("installer:%") {
                        let pct = Double(line.dropFirst(11)) ?? 0
                        if case .running(_, let phase) = item.state { item.state = .running(pct, phase) }
                    } else if line.hasPrefix("installer:PHASE:") {
                        let phase = String(line.dropFirst(16))
                        if case .running(let pct, _) = item.state, !phase.isEmpty { item.state = .running(pct, phase) }
                    } else if line.hasPrefix("installer:STATUS:") {
                        continue
                    } else if !line.isEmpty {
                        let asked = RestartAction(installerLine: line)
                        if asked != .none {
                            announced[ObjectIdentifier(item)] = max(announced[ObjectIdentifier(item)] ?? .none, asked)
                        }
                        let clean = line.hasPrefix("installer: ") ? String(line.dropFirst(11)) : line
                        lastLine = clean
                        item.log += clean + "\n"
                    }
                }
            }
        }

        while !finished {
            consume()
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        consume()

        // Ce qui n'a jamais reçu de fin : mot de passe refusé ou script interrompu.
        let refused = result.all.contains("-128")
        for step in steps where step.script == nil && (remaining[ObjectIdentifier(step.item)] ?? 0) > 0 {
            step.item.state = refused ? .skipped : .failed(
                result.ok ? L("Interrompu") : result.err.trimmingCharacters(in: .whitespacesAndNewlines))
            if refused { step.item.log += L("Autorisation administrateur refusée.") + "\n" }
        }
        for step in steps {
            guard let run = step.script else { continue }
            let state = run.states[step.invocation]
            guard state == .waiting || state == .running else { continue }
            if refused && step.invocation == run.invocations.firstIndex(where: \.root) {
                run.log(L("Autorisation administrateur refusée.") + "\n")
            }
            run.set(step.invocation, refused || result.ok ? .skipped : run.failure(step.invocation, L("Interrompu")))
        }
        try? FileManager.default.removeItem(at: dir)
    }
}
