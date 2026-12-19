import AppKit
import Foundation
import UniformTypeIdentifiers

enum SourceKind: String {
    case pkg, dmg, zip

    static func of(_ url: URL) -> SourceKind? {
        switch url.pathExtension.lowercased() {
        case "pkg", "mpkg": return .pkg
        case "dmg": return .dmg
        case "zip": return .zip
        default: return nil
        }
    }
}

enum Comparison: Int {
    case new, update, same, older, unknown
}

enum Trust: Int {
    case notarized, signed, unnotarized, unsigned, rejected, unknown

    /// Ce que Gatekeeper laisserait passer.
    var ok: Bool { self == .notarized || self == .signed }

    var label: String {
        switch self {
        case .notarized: return L("Notarisé")
        case .signed: return L("Signé")
        case .unnotarized: return L("Non notarisé")
        case .unsigned: return L("Non signé")
        case .rejected: return L("Refusé")
        case .unknown: return L("Inconnu")
        }
    }
}

/// Ce qu'un paquet demande une fois installé, du plus léger au plus lourd.
enum RestartAction: Int, Comparable {
    case none, logout, restart, shutdown

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    /// Valeur de `onConclusion` (fichier Distribution) ou de `postinstall-action` (PackageInfo).
    /// « RecommendRestart » compte comme un redémarrage : l'installeur d'Apple le propose aussi.
    init(declared value: String) {
        switch value.lowercased() {
        case "requirelogout", "logout": self = .logout
        case "requirerestart", "recommendrestart", "restart": self = .restart
        case "requireshutdown", "shutdown": self = .shutdown
        default: self = .none
        }
    }

    /// Ligne de `installer` qui annonce la même chose, au cas où le paquet ne l'a pas déclaré.
    init(installerLine line: String) {
        let l = line.lowercased()
        if l.contains("requires restarting") || l.contains("requires a restart") { self = .restart }
        else if l.contains("requires shutting down") || l.contains("requires a shutdown") { self = .shutdown }
        else if l.contains("requires logging out") || l.contains("requires a logout") { self = .logout }
        else { self = .none }
    }
}

struct PkgRef: Hashable {
    var id: String
    var version: String
    var installed: String?
}

/// Ce qu'un fichier de la file installe réellement : une app à copier, un paquet,
/// ou un installeur InstallBuilder lancé en mode silencieux.
struct Payload: Identifiable {
    enum Kind { case app, pkg, installBuilder, plugin }
    let id = UUID()
    var kind: Kind
    /// Chemin relatif à la racine du conteneur (image montée, archive extraite, dossier du pkg).
    var relativePath: String
    var name: String
    var identifier = ""
    var version = ""
    var installedVersion: String?
    var comparison: Comparison = .unknown
    var trust: Trust = .unknown
    var trustDetail = ""
    var sizeBytes: Int64 = 0
    var hasScripts = false
    var packages: [PkgRef] = []
    var destination = "/"
    var restart: RestartAction = .none
    /// Plug-in : chemin du bundle dans le zip désigné par `relativePath`.
    var archiveMember = ""

    /// Nom du produit, sans le format : « Traverse » pour « Traverse.vst3 ».
    var product: String {
        guard kind == .plugin, !archiveMember.isEmpty else { return name }
        return ((archiveMember as NSString).lastPathComponent as NSString).deletingPathExtension
    }
}

enum ItemState: Equatable {
    case analyzing
    case ready
    case manual(String)
    case unsupported(String)
    case waiting
    /// Avancement de 0 à 100, ou -1 quand il n'est pas mesurable.
    case running(Double, String)
    case done
    case failed(String)
    case skipped

    var rank: Int {
        switch self {
        case .running: return 0
        case .waiting: return 1
        case .analyzing: return 2
        case .failed: return 3
        case .ready: return 4
        case .manual: return 5
        case .skipped: return 6
        case .done: return 7
        case .unsupported: return 8
        }
    }
}

enum ScriptState: Equatable {
    case idle, waiting, running, done, skipped
    case failed(String)
}

final class QueueItem: ObservableObject, Identifiable {
    let id = UUID()
    let url: URL
    let kind: SourceKind
    var fileSize: Int64
    /// Icône du fichier, ou celle de son type quand le fichier n'est pas sur le disque.
    lazy var icon: NSImage = {
        if FileManager.default.fileExists(atPath: url.path) { return NSWorkspace.shared.icon(forFile: url.path) }
        return NSWorkspace.shared.icon(for: UTType(filenameExtension: url.pathExtension) ?? .data)
    }()

    @Published var enabled = false
    @Published var state: ItemState = .analyzing
    @Published var payloads: [Payload] = []
    @Published var notes: [String] = []
    @Published var log = ""
    var hasLicense = false
    /// Script de post-installation rattaché à cet installeur.
    @Published var script: URL? { didSet { if script != oldValue { scriptState = .idle; scriptLog = "" } } }
    @Published var scriptState: ScriptState = .idle
    @Published var scriptLog = ""
    /// Archive zip déjà extraite pendant l'analyse.
    var workDir: URL?
    /// Un installeur de la même image reste à finir à la main : on l'ouvre en fin de lot.
    var openWhenDone = false
    /// Dossier de l'image que cette ligne installe, quand l'image range un produit par dossier.
    var part: String?
    /// Nombre de lignes tirées du même fichier : il ne part à la corbeille que si toutes sont installées.
    var siblings = 1

    init(url: URL, kind: SourceKind) {
        self.url = url
        self.kind = kind
        let v = try? url.resourceValues(forKeys: [.fileSizeKey])
        fileSize = Int64(v?.fileSize ?? 0)
    }

    var displayName: String {
        guard let first = payloads.first else { return part ?? url.deletingPathExtension().lastPathComponent }
        // Les formats d'un même plug-in (AU, VST3, CLAP, AAX) portent un seul nom.
        let products = Set(payloads.map { $0.kind == .plugin ? $0.product : $0.name })
        if products.count == 1, let name = products.first, payloads.count > 1 { return name }
        return payloads.count > 1 ? "\(first.name) +\(payloads.count - 1)" : first.name
    }

    var version: String { payloads.first?.version ?? "" }

    var comparison: Comparison {
        let all = payloads.map(\.comparison)
        if all.isEmpty { return .unknown }
        if all.contains(.update) { return .update }
        if all.contains(.new) { return .new }
        if all.contains(.older) { return .older }
        if all.allSatisfy({ $0 == .same }) { return .same }
        return .unknown
    }

    var installedVersion: String? { payloads.compactMap(\.installedVersion).first }

    var trust: Trust {
        payloads.map(\.trust).max { $0.rawValue < $1.rawValue } ?? .unknown
    }

    var installSize: Int64 { payloads.reduce(0) { $0 + $1.sizeBytes } }

    var restart: RestartAction { payloads.map(\.restart).max() ?? .none }

    var typeLabel: String {
        let src = kind.rawValue.uppercased()
        if case .manual = state { return kind == .pkg ? src : "\(src) → " + L("installeur") }
        guard let p = payloads.first else { return src }
        if kind == .pkg { return "PKG" }
        switch p.kind {
        case .app: return "\(src) → App"
        case .pkg: return "\(src) → PKG"
        case .installBuilder: return "\(src) → InstallBuilder"
        case .plugin: return "\(src) → Plug-in"
        }
    }

    var isManual: Bool { if case .manual = state { return true }; return false }

    /// Peut partir dans le prochain lot.
    var isInstallable: Bool {
        switch state {
        case .ready, .failed, .skipped: return !payloads.isEmpty
        default: return false
        }
    }

    var canToggle: Bool {
        switch state {
        case .analyzing, .unsupported, .waiting, .running, .done: return false
        default: return true
        }
    }
}

struct SavedList: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var paths: [String]
    /// Script de post-installation de chaque fichier, par chemin.
    var scripts: [String: String]?
}

func compareVersions(_ a: String, _ b: String) -> ComparisonResult {
    a.compare(b, options: .numeric)
}
