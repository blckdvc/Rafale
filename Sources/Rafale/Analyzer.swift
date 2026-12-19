import AppKit
import Foundation

/// Montage et démontage des images disque, sans fenêtre du Finder.
enum DiskImage {
    private static var mounted = Set<String>()
    private static let lock = NSLock()

    struct Info {
        var encrypted = false
        var license = false
    }

    static func info(_ url: URL) -> Info? {
        let r = Shell.run("/usr/bin/hdiutil", ["imageinfo", "-plist", url.path])
        guard r.ok, let d = plist(r.out) else { return nil }
        let props = d["Properties"] as? [String: Any] ?? [:]
        return Info(encrypted: props["Encrypted"] as? Bool ?? false,
                    license: props["Software License Agreement"] as? Bool ?? false)
    }

    /// Monte l'image en lecture seule dans un dossier temporaire et rend ses points de montage.
    static func attach(_ url: URL, license: Bool) -> [URL] {
        let r = Shell.run("/usr/bin/hdiutil",
                          ["attach", "-plist", "-nobrowse", "-readonly", "-noverify", "-noautoopen",
                           "-mountrandom", NSTemporaryDirectory(), url.path],
                          stdin: license ? "Y\n" : nil, env: ["PAGER": "/bin/cat"])
        guard r.ok, let d = plist(r.out) else { return [] }
        let entities = d["system-entities"] as? [[String: Any]] ?? []
        let points = entities.compactMap { $0["mount-point"] as? String }
        lock.lock(); points.forEach { mounted.insert($0) }; lock.unlock()
        return points.map { URL(fileURLWithPath: $0) }
    }

    static func detach(_ mountPoint: URL) {
        if !Shell.run("/usr/bin/hdiutil", ["detach", mountPoint.path]).ok {
            Shell.run("/usr/bin/hdiutil", ["detach", mountPoint.path, "-force"])
        }
        lock.lock(); mounted.remove(mountPoint.path); lock.unlock()
    }

    static func detachAll() {
        lock.lock(); let all = mounted; lock.unlock()
        all.forEach { detach(URL(fileURLWithPath: $0)) }
    }

    /// Le texte de la licence peut précéder le plist : on ne garde que celui-ci.
    private static func plist(_ text: String) -> [String: Any]? {
        guard let start = text.range(of: "<?xml") else { return nil }
        let data = Data(text[start.lowerBound...].utf8)
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }
}

/// Donne accès au contenu d'un élément de la file le temps d'une opération.
struct Container {
    let root: URL
    private let mountPoints: [URL]

    static func open(_ item: QueueItem) -> Container? {
        switch item.kind {
        case .pkg:
            return Container(root: item.url.deletingLastPathComponent(), mountPoints: [])
        case .zip:
            guard let dir = item.workDir else { return nil }
            return Container(root: dir, mountPoints: [])
        case .dmg:
            let points = DiskImage.attach(item.url, license: item.hasLicense)
            guard let first = points.first else { return nil }
            return Container(root: first, mountPoints: points)
        }
    }

    func close() { mountPoints.forEach(DiskImage.detach) }
}

enum Analyzer {
    struct Result {
        var payloads: [Payload] = []
        var notes: [String] = []
        var state: ItemState = .ready
        var workDir: URL?
        var hasLicense = false
        /// Un installeur reste à lancer à la main à côté de ce que Rafale installe lui-même.
        var openWhenDone = false
        /// Image qui range un produit par dossier : une ligne par produit dans la file.
        var parts: [Part] = []
    }

    /// Ce qu'un dossier d'une collection installe, pour sa propre ligne.
    struct Part {
        var name: String
        var payloads: [Payload] = []
        var notes: [String] = []
        var state: ItemState = .ready
        var openWhenDone = false
    }

    static func analyze(url: URL, kind: SourceKind) -> Result {
        var r = analyzeKind(url: url, kind: kind)
        switch r.payloads.map(\.restart).max() ?? .none {
        case .none: break
        case .logout: r.notes.append(L("Demande de fermer la session après l'installation."))
        case .restart: r.notes.append(L("Demande de redémarrer le Mac après l'installation."))
        case .shutdown: r.notes.append(L("Demande d'éteindre le Mac après l'installation."))
        }
        return r
    }

    private static func analyzeKind(url: URL, kind: SourceKind) -> Result {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return Result(state: .unsupported(L("Fichier introuvable")))
        }
        switch kind {
        case .pkg:
            return Result(payloads: [inspectPkg(url, relative: url.lastPathComponent)])
        case .dmg:
            return analyzeDMG(url)
        case .zip:
            return analyzeZIP(url)
        }
    }

    // MARK: Images disque

    private static func analyzeDMG(_ url: URL) -> Result {
        var r = Result()
        guard let info = DiskImage.info(url) else {
            r.state = .unsupported(L("Image disque illisible"))
            return r
        }
        if info.encrypted {
            r.state = .unsupported(L("Image chiffrée : mot de passe requis"))
            return r
        }
        r.hasLicense = info.license
        if info.license { r.notes.append(L("Licence de l'image acceptée automatiquement au montage.")) }
        let points = DiskImage.attach(url, license: info.license)
        guard let root = points.first else {
            r.state = .unsupported(L("Montage impossible"))
            return r
        }
        scan(root: root, into: &r)
        points.forEach(DiskImage.detach)
        return r
    }

    // MARK: Archives

    private static func analyzeZIP(_ url: URL) -> Result {
        var r = Result()
        // Coup d'œil à la table de l'archive avant de l'extraire pour rien.
        let listing = Shell.run("/usr/bin/zipinfo", ["-1", url.path]).out
        let wanted = listing.split(separator: "\n").contains { line in
            let parts = line.split(separator: "/", omittingEmptySubsequences: true)
            guard parts.first != "__MACOSX" else { return false }
            return parts.prefix(2).contains { p in
                let l = p.lowercased()
                return l.hasSuffix(".app") || l.hasSuffix(".pkg") || l.hasSuffix(".mpkg")
            }
        }
        guard wanted else {
            r.state = .unsupported(L("Rien d'installable dans l'archive"))
            return r
        }
        let dir = Scratch.make("zip")
        guard Shell.run("/usr/bin/ditto", ["-x", "-k", url.path, dir.path]).ok else {
            try? FileManager.default.removeItem(at: dir)
            r.state = .unsupported(L("Archive illisible"))
            return r
        }
        r.workDir = dir
        scan(root: dir, into: &r)
        return r
    }

    // MARK: Contenu d'un conteneur

    private static func visible(_ dir: URL) -> [URL] {
        let all = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        return all.filter { $0.lastPathComponent != "__MACOSX" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    private static func isPlainFolder(_ u: URL) -> Bool {
        !["app", "pkg", "mpkg"].contains(u.pathExtension.lowercased())
            && (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    private static func scan(root: URL, into r: inout Result) {
        var dir = root
        var prefix = ""
        var entries = visible(dir)
        // Archive dont tout le contenu est rangé dans un seul dossier.
        if entries.count == 1, let only = entries.first, isPlainFolder(only) {
            dir = only
            prefix = only.lastPathComponent + "/"
            entries = visible(dir)
        }
        var found = Result()
        scanFolder(entries, prefix: prefix, into: &found)

        // Image qui range un installeur par dossier (une collection) : on les parcourt tous.
        let folders = entries.filter(isPlainFolder)
        if case .unsupported = found.state, folders.count > 1 {
            var ready: [Result] = [], manual: [Result] = []
            var parts: [Part] = []
            for f in folders {
                var part = Result()
                scanFolder(visible(f), prefix: prefix + f.lastPathComponent + "/", into: &part)
                switch part.state {
                case .ready where !part.payloads.isEmpty: ready.append(part)
                case .manual: manual.append(part)
                default: continue
                }
                parts.append(Part(name: f.lastPathComponent, payloads: part.payloads, notes: r.notes + part.notes,
                                  state: part.state, openWhenDone: part.openWhenDone))
            }
            if parts.count > 1 { r.parts = parts }
            if !ready.isEmpty {
                found = Result()
                found.payloads = ready.flatMap(\.payloads)
                found.notes = ready.flatMap(\.notes) + manual.flatMap(\.notes)
                found.openWhenDone = !manual.isEmpty
            } else if let first = manual.first {
                found = first
                found.notes = manual.flatMap(\.notes)
            }
        }
        r.payloads = found.payloads
        r.notes += found.notes
        r.state = found.state
        r.openWhenDone = found.openWhenDone
    }

    private static func scanFolder(_ entries: [URL], prefix: String, into r: inout Result) {
        func isUninstaller(_ u: URL) -> Bool {
            let l = u.lastPathComponent.lowercased()
            return l.contains("uninstall") || l.contains("désinstall") || l.contains("desinstall")
        }
        func isInstallerApp(_ u: URL) -> Bool {
            let l = u.lastPathComponent.lowercased()
            return l.contains("install") || l.contains("setup")
        }

        let apps = entries.filter { $0.pathExtension.lowercased() == "app" && !isUninstaller($0) }
        let realApps = apps.filter { !isInstallerApp($0) }
        let pkgs = entries.filter { ["pkg", "mpkg"].contains($0.pathExtension.lowercased()) && !isUninstaller($0) }

        if !realApps.isEmpty {
            r.payloads = realApps.map { inspectApp($0, relative: prefix + $0.lastPathComponent) }
        } else if !pkgs.isEmpty {
            r.payloads = pkgs.map { inspectPkg($0, relative: prefix + $0.lastPathComponent) }
        } else if !apps.isEmpty {
            // Beaucoup d'« installeurs » ne font que poser un paquet, une app ou des plug-ins qu'ils
            // transportent. Une image peut en réunir plusieurs : chacun est examiné.
            var byHand: [URL] = []
            for wrapper in apps {
                if let found = embedded(in: wrapper) {
                    let base = prefix + wrapper.lastPathComponent + "/"
                    if found.pkgs.isEmpty {
                        let trust = found.plugins.isEmpty ? (Trust.unknown, "") : assess(wrapper, type: "execute")
                        r.payloads += found.apps.map { inspectApp($0, relative: base + $0.relativePath(from: wrapper)) }
                            + found.plugins.map {
                                inspectPlugin($0.archive, member: $0.member,
                                              relative: base + $0.archive.relativePath(from: wrapper), trust: trust)
                            }
                    } else {
                        r.payloads += found.pkgs.map { inspectPkg($0, relative: base + $0.relativePath(from: wrapper)) }
                    }
                    r.notes.append(L("Tiré de « %@ » : installé sans ouvrir l'assistant.", wrapper.lastPathComponent))
                    if found.pkgs.isEmpty, !found.ignored.isEmpty {
                        r.notes.append(L("Non installé : %@.", found.ignored.joined(separator: ", ")))
                    }
                } else if isInstallBuilder(wrapper) {
                    // InstallBuilder sait s'installer sans assistant ; en cas d'échec on l'ouvre à la main.
                    r.payloads.append(inspectInstallBuilder(wrapper, relative: prefix + wrapper.lastPathComponent))
                    r.notes.append(L("Installeur InstallBuilder : lancé sans assistant, ouvert à la main s'il refuse."))
                } else {
                    byHand.append(wrapper)
                }
            }
            r.notes += byHand.map { L("Contient « %@ », à lancer à la main.", $0.lastPathComponent) }
            if r.payloads.isEmpty {
                r.state = .manual(L("Installeur interactif : ouvert à la fin du lot"))
            } else {
                r.openWhenDone = !byHand.isEmpty
            }
        } else {
            r.state = .unsupported(L("Rien d'installable trouvé"))
        }
    }

    // MARK: Contenu d'un installeur

    struct Embedded {
        var pkgs: [URL] = []
        var apps: [URL] = []
        /// Plug-ins audio rangés dans des zips (`vst3.zip`, `component.zip`…).
        var plugins: [PluginRef] = []
        /// Zips de `Resources` sans plug-in reconnu (préréglages, documentation…).
        var ignored: [String] = []
    }

    struct PluginRef: Equatable {
        var archive: URL
        /// Chemin du bundle dans l'archive, par exemple « Traverse.vst3 ».
        var member: String
    }

    /// Paquets et apps transportés par un installeur `.app`, qu'on peut installer sans lancer celui-ci.
    /// Les paquets peuvent être n'importe où dans `Contents` ; une app n'est retenue que dans
    /// `Contents/Resources`, et seulement si elle est seule ou porte le nom du produit, pour ne pas
    /// prendre un utilitaire interne pour l'app à installer.
    static func embedded(in installer: URL) -> Embedded? {
        let contents = installer.appendingPathComponent("Contents")
        let resources = contents.appendingPathComponent("Resources").standardizedFileURL.path + "/"
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: contents, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                         options: [.skipsHiddenFiles]) else { return nil }
        var found = Embedded()
        var apps: [URL] = []
        for case let url as URL in walker {
            let ext = url.pathExtension.lowercased()
            let name = url.lastPathComponent.lowercased()
            let uninstaller = name.contains("uninstall") || name.contains("désinstall") || name.contains("desinstall")
            switch ext {
            case "pkg", "mpkg":
                walker.skipDescendants()
                if !uninstaller { found.pkgs.append(url) }
            case "app":
                walker.skipDescendants()
                let inResources = url.standardizedFileURL.path.hasPrefix(resources)
                let installerLike = name.contains("install") || name.contains("setup")
                if inResources, !uninstaller, !installerLike,
                   fm.fileExists(atPath: url.appendingPathComponent("Contents/Info.plist").path) {
                    apps.append(url)
                }
            case "zip":
                guard url.standardizedFileURL.path.hasPrefix(resources), !uninstaller else { break }
                let members = pluginMembers(of: url)
                if members.isEmpty { found.ignored.append(url.lastPathComponent) }
                found.plugins += members.map { PluginRef(archive: url, member: $0) }
            case "framework", "bundle", "plugin", "appex", "xpc", "kext", "dylib", "lproj", "nib", "storyboardc":
                walker.skipDescendants()
            default:
                if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                    walker.skipDescendants()
                }
            }
        }
        if apps.count == 1 {
            found.apps = apps
        } else {
            let product = productName(of: installer)
            if !product.isEmpty {
                found.apps = apps.filter {
                    $0.deletingPathExtension().lastPathComponent.lowercased().hasPrefix(product)
                }
            }
        }
        let sort: (URL, URL) -> Bool = { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        found.pkgs.sort(by: sort)
        found.apps.sort(by: sort)
        found.plugins.sort { sort($0.archive, $1.archive) }
        found.ignored.sort()
        return found.pkgs.isEmpty && found.apps.isEmpty && found.plugins.isEmpty ? nil : found
    }

    // MARK: Plug-ins audio

    /// Dossier système de chaque format de plug-in.
    static let pluginFolders: [String: String] = [
        "component": "/Library/Audio/Plug-Ins/Components",
        "vst3": "/Library/Audio/Plug-Ins/VST3",
        "vst": "/Library/Audio/Plug-Ins/VST",
        "clap": "/Library/Audio/Plug-Ins/CLAP",
        "aaxplugin": "/Library/Application Support/Avid/Audio/Plug-Ins",
    ]

    static let pluginFormats: [String: String] = [
        "component": "AU", "vst3": "VST3", "vst": "VST", "clap": "CLAP", "aaxplugin": "AAX",
    ]

    /// Bundles de plug-ins d'une archive, à la racine ou dans un premier dossier.
    static func pluginMembers(of zip: URL) -> [String] {
        let listing = Shell.run("/usr/bin/zipinfo", ["-1", zip.path]).out
        return pluginMembers(listing: listing)
    }

    static func pluginMembers(listing: String) -> [String] {
        var members: [String] = []
        for line in listing.split(separator: "\n") {
            let parts = line.split(separator: "/", omittingEmptySubsequences: true).prefix(2).map(String.init)
            guard parts.first != "__MACOSX" else { continue }
            for (i, part) in parts.enumerated() where pluginFolders[(part as NSString).pathExtension.lowercased()] != nil {
                let member = parts[0...i].joined(separator: "/")
                if !members.contains(member) { members.append(member) }
                break
            }
        }
        return members
    }

    static func inspectPlugin(_ zip: URL, member: String, relative: String, trust: (Trust, String)) -> Payload {
        let bundle = (member as NSString).lastPathComponent
        let ext = (bundle as NSString).pathExtension.lowercased()
        let base = (bundle as NSString).deletingPathExtension
        var p = Payload(kind: .plugin, relativePath: relative, name: "\(base) (\(pluginFormats[ext] ?? ext.uppercased()))")
        p.archiveMember = member
        p.destination = (pluginFolders[ext] ?? "/Library/Audio/Plug-Ins") + "/" + bundle
        (p.trust, p.trustDetail) = trust

        // Seul l'Info.plist est extrait pour lire la version.
        let dir = Scratch.make("plugin")
        defer { try? FileManager.default.removeItem(at: dir) }
        Shell.run("/usr/bin/unzip", ["-qq", "-o", zip.path, member + "/Contents/Info.plist", "-d", dir.path])
        let info = NSDictionary(contentsOf: dir.appendingPathComponent(member + "/Contents/Info.plist"))
        p.identifier = info?["CFBundleIdentifier"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        p.version = info?["CFBundleShortVersionString"] as? String ?? build

        // « 12 files, 3456789 bytes uncompressed, … » : la taille du plug-in une fois extrait.
        let total = Shell.run("/usr/bin/zipinfo", ["-t", zip.path]).out.split(separator: " ")
        if let i = total.firstIndex(where: { $0.hasPrefix("bytes") }), i > 0 { p.sizeBytes = Int64(total[i - 1]) ?? 0 }

        if let cur = NSDictionary(contentsOfFile: p.destination + "/Contents/Info.plist") {
            let curBuild = cur["CFBundleVersion"] as? String ?? ""
            let curVersion = cur["CFBundleShortVersionString"] as? String ?? curBuild
            p.installedVersion = curVersion
            var order = compareVersions(p.version, curVersion)
            if order == .orderedSame { order = compareVersions(build, curBuild) }
            p.comparison = order == .orderedDescending ? .update : order == .orderedSame ? .same : .older
        } else {
            p.comparison = .new
        }
        return p
    }

    /// Installeur fait avec InstallBuilder (VMware/Broadcom) : un lanceur `installbuilder.sh`
    /// qui choisit le binaire de l'architecture, et accepte `--mode unattended`.
    static func isInstallBuilder(_ app: URL) -> Bool {
        FileManager.default.isExecutableFile(atPath: installBuilderLauncher(app).path)
    }

    static func installBuilderLauncher(_ app: URL) -> URL {
        app.appendingPathComponent("Contents/MacOS/installbuilder.sh")
    }

    /// Arguments du mode silencieux : aucune fenêtre, aucune question.
    static let installBuilderArguments = ["--mode", "unattended", "--unattendedmodeui", "none"]

    static func inspectInstallBuilder(_ url: URL, relative: String) -> Payload {
        let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist"))
        var name = (info?["CFBundleDisplayName"] as? String) ?? (info?["CFBundleName"] as? String) ?? ""
        if name.isEmpty || name.lowercased().contains("installbuilder") {
            name = url.deletingPathExtension().lastPathComponent
        }
        var p = Payload(kind: .installBuilder, relativePath: relative, name: name)
        p.identifier = info?["CFBundleIdentifier"] as? String ?? ""
        p.version = info?["CFBundleShortVersionString"] as? String ?? info?["CFBundleVersion"] as? String ?? ""
        p.destination = ""
        let du = Shell.run("/usr/bin/du", ["-sk", url.path]).out
        p.sizeBytes = (Int64(du.split(separator: "\t").first ?? "") ?? 0) * 1024
        (p.trust, p.trustDetail) = assess(url, type: "execute")
        // L'installeur seul sait où il pose ses fichiers : pas de version en place à comparer.
        p.comparison = .unknown
        return p
    }

    /// « MAP-1.2.1-installer » → « map », « Install Foo Pro » → « foo pro ».
    static func productName(of installer: URL) -> String {
        var s = installer.deletingPathExtension().lastPathComponent.lowercased()
        for word in ["installer", "install", "setup"] { s = s.replacingOccurrences(of: word, with: " ") }
        s = s.replacingOccurrences(of: "[0-9]+(\\.[0-9]+)*", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "[-_ .]+", with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespaces)
    }

    // MARK: Apps

    static func inspectApp(_ url: URL, relative: String) -> Payload {
        let name = url.deletingPathExtension().lastPathComponent
        var p = Payload(kind: .app, relativePath: relative, name: name)
        p.destination = "/Applications/" + url.lastPathComponent
        let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist"))
        p.identifier = info?["CFBundleIdentifier"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        p.version = info?["CFBundleShortVersionString"] as? String ?? build

        let du = Shell.run("/usr/bin/du", ["-sk", url.path]).out
        p.sizeBytes = (Int64(du.split(separator: "\t").first ?? "") ?? 0) * 1024
        (p.trust, p.trustDetail) = assess(url, type: "execute")

        // Version déjà en place : d'abord à la destination, sinon là où macOS connaît l'app.
        var installed = URL(fileURLWithPath: p.destination)
        if !FileManager.default.fileExists(atPath: installed.path), !p.identifier.isEmpty,
           let known = NSWorkspace.shared.urlForApplication(withBundleIdentifier: p.identifier),
           known.path.hasPrefix("/Applications/") || known.path.hasPrefix(NSHomeDirectory() + "/Applications/") {
            installed = known
        }
        if let cur = NSDictionary(contentsOf: installed.appendingPathComponent("Contents/Info.plist")) {
            let curBuild = cur["CFBundleVersion"] as? String ?? ""
            let curVersion = cur["CFBundleShortVersionString"] as? String ?? curBuild
            p.installedVersion = curVersion
            var order = compareVersions(p.version, curVersion)
            if order == .orderedSame { order = compareVersions(build, curBuild) }
            p.comparison = order == .orderedDescending ? .update : order == .orderedSame ? .same : .older
        } else {
            p.comparison = .new
        }
        return p
    }

    // MARK: Paquets

    static func inspectPkg(_ url: URL, relative: String) -> Payload {
        let fallbackName = url.deletingPathExtension().lastPathComponent
        var p = Payload(kind: .pkg, relativePath: relative, name: fallbackName)
        (p.trust, p.trustDetail) = assess(url, type: "install")

        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        if isDir.boolValue {
            // Ancien paquet en dossier : installable, mais sans métadonnées exploitables.
            let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist"))
            p.identifier = info?["CFBundleIdentifier"] as? String ?? ""
            p.version = info?["CFBundleShortVersionString"] as? String ?? ""
            return p
        }

        let toc = Shell.run("/usr/bin/xar", ["-tf", url.path]).out.split(separator: "\n").map(String.init)
        let wanted = toc.filter { $0 == "Distribution" || $0 == "PackageInfo" || $0.hasSuffix("/PackageInfo") }
        p.hasScripts = toc.contains { $0 == "Scripts" || $0.hasSuffix("/Scripts") }
        guard !wanted.isEmpty else { return p }
        let dir = Scratch.make("pkg")
        defer { try? FileManager.default.removeItem(at: dir) }
        Shell.run("/usr/bin/xar", ["-xf", url.path, "-C", dir.path] + wanted)

        var distVersion = ""
        var distRefs: [PkgRef] = []
        if let doc = try? XMLDocument(contentsOf: dir.appendingPathComponent("Distribution")),
           let root = doc.rootElement() {
            p.restart = max(p.restart, restartAction(distribution: root))
            if let title = root.elements(forName: "title").first?.stringValue?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !title.isEmpty, title.range(of: "^[A-Z0-9_.-]+$", options: .regularExpression) == nil {
                p.name = title
            }
            if let product = root.elements(forName: "product").first {
                distVersion = product.attribute(forName: "version")?.stringValue ?? ""
                p.identifier = product.attribute(forName: "id")?.stringValue ?? ""
            }
            for ref in root.elements(forName: "pkg-ref") {
                guard let id = ref.attribute(forName: "id")?.stringValue,
                      let v = ref.attribute(forName: "version")?.stringValue, !v.isEmpty else { continue }
                if !distRefs.contains(where: { $0.id == id }) { distRefs.append(PkgRef(id: id, version: v)) }
            }
        }

        var refs: [PkgRef] = []
        // Bundle principal déclaré par le paquet : sa version parle plus que celle du paquet,
        // souvent laissée à « 1.0 » par l'éditeur.
        var mainBundle: (version: String, build: String, path: String, isApp: Bool)?
        for name in wanted where name.hasSuffix("PackageInfo") {
            guard let doc = try? XMLDocument(contentsOf: dir.appendingPathComponent(name)),
                  let root = doc.rootElement(),
                  let id = root.attribute(forName: "identifier")?.stringValue else { continue }
            refs.append(PkgRef(id: id, version: root.attribute(forName: "version")?.stringValue ?? ""))
            p.restart = max(p.restart, restartAction(packageInfo: root))
            let location = root.attribute(forName: "install-location")?.stringValue ?? "/"
            for node in (try? root.nodes(forXPath: ".//bundle[@CFBundleShortVersionString]")) ?? [] {
                guard let b = node as? XMLElement, (b.parent as? XMLElement)?.name != "bundle",
                      let rel = b.attribute(forName: "path")?.stringValue,
                      let v = b.attribute(forName: "CFBundleShortVersionString")?.stringValue else { continue }
                let isApp = rel.hasSuffix(".app")
                if mainBundle == nil || (isApp && mainBundle?.isApp == false) {
                    let full = (location as NSString).appendingPathComponent(String(rel.dropFirst(rel.hasPrefix("./") ? 2 : 0)))
                    mainBundle = (v, b.attribute(forName: "CFBundleVersion")?.stringValue ?? "", full, isApp)
                }
            }
            if let payload = root.elements(forName: "payload").first,
               let kb = Int64(payload.attribute(forName: "installKBytes")?.stringValue ?? "") {
                p.sizeBytes += kb * 1024
            }
        }
        if refs.isEmpty { refs = distRefs }

        for i in refs.indices { refs[i].installed = installedPkgVersion(refs[i].id) }
        p.packages = refs
        if p.identifier.isEmpty { p.identifier = refs.first?.id ?? "" }
        p.version = distVersion.isEmpty ? (refs.first?.version ?? "") : distVersion
        p.installedVersion = refs.compactMap(\.installed).first

        let known = refs.filter { $0.installed != nil }
        if refs.isEmpty {
            p.comparison = .unknown
        } else if known.isEmpty {
            p.comparison = .new
        } else {
            let orders = known.map { compareVersions($0.version, $0.installed ?? "") }
            if orders.contains(.orderedDescending) || known.count < refs.count {
                p.comparison = .update
            } else if orders.allSatisfy({ $0 == .orderedSame }) {
                p.comparison = .same
            } else {
                p.comparison = .older
            }
        }

        if let b = mainBundle {
            p.version = b.version
            if let cur = NSDictionary(contentsOfFile: b.path + "/Contents/Info.plist") {
                let curBuild = cur["CFBundleVersion"] as? String ?? ""
                let curVersion = cur["CFBundleShortVersionString"] as? String ?? curBuild
                p.installedVersion = curVersion
                var order = compareVersions(b.version, curVersion)
                if order == .orderedSame { order = compareVersions(b.build, curBuild) }
                p.comparison = order == .orderedDescending ? .update : order == .orderedSame ? .same : .older
            } else if known.isEmpty {
                p.comparison = .new
            }
        }
        return p
    }

    /// Les `pkg-ref` d'un fichier Distribution peuvent porter `onConclusion`, à n'importe quelle profondeur.
    static func restartAction(distribution root: XMLElement) -> RestartAction {
        let refs = (try? root.nodes(forXPath: ".//pkg-ref[@onConclusion]")) ?? []
        return refs.compactMap { ($0 as? XMLElement)?.attribute(forName: "onConclusion")?.stringValue }
            .map(RestartAction.init(declared:)).max() ?? .none
    }

    /// Un PackageInfo déclare `postinstall-action` sur son élément racine.
    static func restartAction(packageInfo root: XMLElement) -> RestartAction {
        RestartAction(declared: root.attribute(forName: "postinstall-action")?.stringValue ?? "")
    }

    private static func installedPkgVersion(_ id: String) -> String? {
        let r = Shell.run("/usr/sbin/pkgutil", ["--pkg-info-plist", id])
        guard r.ok, let d = try? PropertyListSerialization.propertyList(from: Data(r.out.utf8), format: nil),
              let dict = d as? [String: Any] else { return nil }
        return dict["pkg-version"] as? String
    }

    // MARK: Signature

    /// Lit le verdict de Gatekeeper. La ligne « source » reste fiable même quand les
    /// vérifications sont désactivées sur la machine, alors que le code de retour ne l'est plus.
    static func assess(_ url: URL, type: String) -> (Trust, String) {
        let r = Shell.run("/usr/sbin/spctl", ["--assess", "--type", type, "-vv", url.path])
        var source = "", origin = ""
        for line in r.all.split(separator: "\n") {
            if line.hasPrefix("source=") { source = String(line.dropFirst(7)) }
            if line.hasPrefix("origin=") { origin = String(line.dropFirst(7)) }
        }
        for prefix in ["Developer ID Application: ", "Developer ID Installer: "] where origin.hasPrefix(prefix) {
            origin = String(origin.dropFirst(prefix.count))
        }
        let detail = origin.isEmpty ? source : origin
        let s = source.lowercased()
        if s.contains("unnotarized") { return (.unnotarized, detail) }
        if s.contains("notarized") { return (.notarized, detail) }
        if s.contains("no usable signature") || s.contains("unsigned") { return (.unsigned, "") }
        if s.contains("apple system") || s.contains("mac app store") || s.contains("developer id") {
            return (.signed, detail)
        }
        if source.isEmpty { return type == "install" ? pkgSignature(url) : appSignature(url) }
        return (r.ok ? .signed : .rejected, detail)
    }

    /// Quand Gatekeeper ne dit rien de la provenance, on lit la signature elle-même.
    private static func appSignature(_ url: URL) -> (Trust, String) {
        let text = Shell.run("/usr/bin/codesign", ["-dvv", url.path]).all
        if text.contains("Signature=adhoc") { return (.unsigned, L("Signature locale (ad hoc)")) }
        guard let line = text.split(separator: "\n").first(where: { $0.hasPrefix("Authority=") }) else {
            return (.unsigned, "")
        }
        let authority = String(line.dropFirst(10))
        if authority.hasPrefix("Developer ID Application: ") {
            let name = String(authority.dropFirst(26))
            let notarized = Shell.run("/usr/bin/codesign", ["--verify", "-R=notarized", url.path]).ok
            return (notarized ? .notarized : .unnotarized, name)
        }
        if authority.hasPrefix("Apple ") || authority == "Software Signing" { return (.signed, authority) }
        return (.unsigned, authority)
    }

    private static func pkgSignature(_ url: URL) -> (Trust, String) {
        let text = Shell.run("/usr/sbin/pkgutil", ["--check-signature", url.path]).all
        if text.contains("no signature") { return (.unsigned, "") }
        var name = ""
        if let line = text.split(separator: "\n").first(where: { $0.contains("1. ") }),
           let r = line.range(of: "1. ") {
            name = String(line[r.upperBound...]).replacingOccurrences(of: "Developer ID Installer: ", with: "")
        }
        if text.contains("trusted by the Apple notary service") { return (.notarized, name) }
        if text.contains("issued by Apple") { return (.unnotarized, name) }
        return (.unknown, name)
    }

    // MARK: Scripts d'un paquet

    /// Texte des scripts exécutés en root par un paquet, pour les lire avant d'installer.
    static func scripts(of pkg: URL) -> String {
        let toc = Shell.run("/usr/bin/xar", ["-tf", pkg.path]).out.split(separator: "\n").map(String.init)
        let wanted = toc.filter { $0 == "Scripts" || $0.hasSuffix("/Scripts") }
        guard !wanted.isEmpty else { return L("Ce paquet n'exécute aucun script.") }
        let dir = Scratch.make("scripts")
        defer { try? FileManager.default.removeItem(at: dir) }
        Shell.run("/usr/bin/xar", ["-xf", pkg.path, "-C", dir.path] + wanted)

        var text = ""
        for name in wanted {
            let archive = dir.appendingPathComponent(name)
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: archive.path, isDirectory: &isDir)
            var folder = archive
            if !isDir.boolValue {
                folder = Scratch.make("cpio")
                Shell.run("/bin/sh", ["-c",
                    "cd \"$1\" && (/usr/bin/gunzip -c \"$2\" 2>/dev/null || /bin/cat \"$2\") | /usr/bin/cpio -i 2>/dev/null",
                    "sh", folder.path, archive.path])
            }
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            let main = files.filter { ["preinstall", "postinstall"].contains($0.lastPathComponent) }
            let others = files.filter { !main.contains($0) }.map(\.lastPathComponent).sorted()
            let owner = name == "Scripts" ? "" : String(name.dropLast("/Scripts".count)) + " — "
            for f in main.sorted(by: { $0.lastPathComponent > $1.lastPathComponent }) {
                text += "━━━ \(owner)\(f.lastPathComponent) ━━━\n"
                if let data = try? Data(contentsOf: f), let s = String(data: data.prefix(200_000), encoding: .utf8) {
                    text += s + "\n\n"
                } else {
                    text += L("(fichier binaire)") + "\n\n"
                }
            }
            if !others.isEmpty {
                text += "━━━ \(owner)" + L("autres fichiers") + " ━━━\n" + others.joined(separator: "\n") + "\n\n"
            }
            if folder != archive { try? FileManager.default.removeItem(at: folder) }
        }
        return text.isEmpty ? L("Ce paquet n'exécute aucun script.") : text
    }
}

extension URL {
    /// Chemin de cette URL sous `base`, sans `/` de tête.
    func relativePath(from base: URL) -> String {
        let root = base.standardizedFileURL.path
        let full = standardizedFileURL.path
        guard full.hasPrefix(root + "/") else { return lastPathComponent }
        return String(full.dropFirst(root.count + 1))
    }
}
