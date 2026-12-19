import AppKit
import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @AppStorage(Zoom.key) private var zoom = 1.0
    @AppStorage("trashSources") private var trashSources = false
    @AppStorage("ignoreGatekeeper") private var ignoreGatekeeper = false
    @AppStorage("showInspector") private var showInspector = true
    @State private var dropping = false

    var body: some View {
        VStack(spacing: 0) {
            if model.items.isEmpty {
                emptyState
            } else {
                QueueTable(model: model, zoom: zoom)
            }
            Divider()
            statusBar
        }
        .overlay {
            if dropping {
                RoundedRectangle(cornerRadius: 10 * zoom)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3 * zoom, dash: [8 * zoom]))
                    .padding(6 * zoom)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropping) { providers in
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    DispatchQueue.main.async { model.add([url]) }
                }
            }
            return true
        }
        .inspector(isPresented: $showInspector) {
            InspectorView()
                .inspectorColumnWidth(min: 240 * zoom, ideal: 320 * zoom, max: 520 * zoom)
        }
        .toolbar { toolbar }
        .background(WindowSetup())
        .frame(minWidth: 760 * zoom, minHeight: 380 * zoom)
        .onAppear { AppDelegate.openMain = { openWindow(id: "main") } }
    }

    // MARK: Barre d'outils

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button { openWindow(id: "about") } label: {
                HStack(spacing: 7 * zoom) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable().frame(width: 24 * zoom, height: 24 * zoom)
                    Text("Rafale").font(.system(size: 15 * zoom, weight: .semibold))
                }
                .padding(.horizontal, 4 * zoom)
            }
            .buttonStyle(.plain)
            .help(L("À propos de Rafale"))
        }
        // Le logo reste à gauche, toutes les actions sont calées à droite.
        ToolbarItem(placement: .principal) { Spacer() }
        ToolbarItemGroup(placement: .primaryAction) {
            Button { model.pickFiles() } label: { icon("plus", "Ajouter") }
                .help(L("Ajouter des fichiers ou un dossier"))
                .disabled(model.running)

            Menu {
                if model.lists.isEmpty {
                    Text(L("Aucune liste enregistrée"))
                } else {
                    ForEach(model.lists) { list in
                        Button(L("%@ (%d fichiers)", list.name, list.paths.count)) { model.load(list) }
                    }
                }
                Divider()
                Button(L("Enregistrer la file comme liste…")) { model.askListName() }
                    .disabled(model.items.isEmpty)
                if !model.lists.isEmpty {
                    Menu(L("Supprimer une liste")) {
                        ForEach(model.lists) { list in Button(list.name) { model.delete(list) } }
                    }
                }
            } label: { icon("list.bullet.rectangle", "Listes") }
                .help(L("Listes enregistrées"))
                .disabled(model.running)

            Button { model.reveal(model.selection) } label: { icon("folder", "Afficher dans le Finder") }
                .help(L("Afficher dans le Finder"))
                .disabled(model.selection.isEmpty)

            Button { model.remove(model.selection) } label: { icon("minus.circle", "Retirer") }
                .help(L("Retirer de la file"))
                .disabled(model.selection.isEmpty || model.running)

            Button { showInspector.toggle() } label: { icon("sidebar.right", "Détails") }
                .help(L("Afficher ou masquer les détails"))

            if model.running {
                Button { model.stop() } label: {
                    Label(model.stopping ? L("Arrêt…") : L("Arrêter"), systemImage: "stop.fill")
                        .labelStyle(.titleAndIcon).font(.system(size: 13 * zoom))
                }
                .disabled(model.stopping)
                .help(L("Termine l'opération en cours puis s'arrête"))
            } else {
                Button { model.install() } label: {
                    Label(L("Installer"), systemImage: "arrow.down.to.line")
                        .labelStyle(.titleAndIcon).font(.system(size: 13 * zoom, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canInstall)
                .help(L("Installer tout ce qui est coché"))
            }
        }
    }

    private func icon(_ symbol: String, _ title: String) -> some View {
        Label(L(title), systemImage: symbol).font(.system(size: 13 * zoom))
    }

    // MARK: File vide

    private var emptyState: some View {
        VStack(spacing: 12 * zoom) {
            Image(systemName: "square.and.arrow.down.on.square")
                .font(.system(size: 52 * zoom, weight: .light))
                .foregroundStyle(.secondary)
            Text(L("Déposez ici vos .dmg, .pkg et .zip"))
                .font(.system(size: 20 * zoom, weight: .semibold))
            Text(L("Ou un dossier entier : Rafale y trouve tous les installeurs, les analyse, puis les installe d'une traite avec un seul mot de passe."))
                .font(.system(size: 13 * zoom))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440 * zoom)
            Text(L("Un script .sh ou .py rangé à côté d'un installeur est exécuté après son installation."))
                .font(.system(size: 12 * zoom))
                .foregroundStyle(.tertiary)
            Button(L("Choisir des fichiers…")) { model.pickFiles() }
                .controlSize(.large)
                .font(.system(size: 13 * zoom))
                .padding(.top, 4 * zoom)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Barre d'état

    private var statusBar: some View {
        HStack(spacing: 12 * zoom) {
            if let p = model.batchProgress, p.total > 0 {
                ProgressView(value: Double(p.done), total: Double(p.total)).frame(width: 140 * zoom)
                Text(L("%d sur %d", p.done, p.total)).monospacedDigit()
            } else if let summary = model.summary {
                Text(summary).lineLimit(1).truncationMode(.tail)
            } else {
                Text(counts).lineLimit(1)
            }
            Spacer()
            if model.items.contains(where: { $0.state == .done }) && !model.running {
                Button(L("Retirer ce qui est installé")) { model.clearDone() }
                    .buttonStyle(.link)
            }
            Toggle(L("Ignorer les alertes Gatekeeper"), isOn: $ignoreGatekeeper)
                .toggleStyle(.checkbox)
                .help(L("Coche d'office les éléments non signés ou non notarisés et les installe sans demander confirmation."))
                .onChange(of: ignoreGatekeeper) { model.gatekeeperSettingChanged() }
            Toggle(L("Mettre les fichiers installés à la corbeille"), isOn: $trashSources)
                .toggleStyle(.checkbox)
        }
        .font(.system(size: 12 * zoom))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12 * zoom)
        .frame(height: 30 * zoom)
    }

    private var counts: String {
        if model.items.isEmpty { return L("File vide") }
        let todo = model.toInstall
        var parts = [L("%d élément(s)", model.items.count), L("%d à installer", todo.count)]
        let size = todo.reduce(Int64(0)) { $0 + max($1.installSize, $1.fileSize) }
        if size > 0 { parts.append(formatBytes(size)) }
        if model.analyzing > 0 { parts.append(L("%d en cours d'analyse", model.analyzing)) }
        return parts.joined(separator: " · ")
    }
}

/// Réglages de la fenêtre que SwiftUI n'expose pas : position mémorisée, titre masqué.
struct WindowSetup: NSViewRepresentable {
    final class Probe: NSView {
        private var done = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, !done else { return }
            done = true
            window.titleVisibility = .hidden
            // La scène « main » de SwiftUI porte déjà un nom d'enregistrement automatique
            // (setFrameAutosaveName) : taille et position reviennent au lancement. Lui en
            // donner un second ferait s'écraser les deux positions enregistrées.
            if window.frameAutosaveName.isEmpty { window.setFrameAutosaveName("main") }
        }
    }

    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

// MARK: Détails de l'élément sélectionné

struct InspectorView: View {
    @EnvironmentObject var model: AppModel
    @AppStorage(Zoom.key) private var zoom = 1.0

    var body: some View {
        Group {
            if let script = model.selectedGroup, model.members(of: script).count > 1 {
                GroupDetail(script: script).id(script)
            } else if let item = model.selectedItems.first, model.selection.count == 1 {
                ItemDetail(item: item).id(item.id)
            } else {
                Text(model.selection.isEmpty ? L("Sélectionnez un élément pour voir ses détails")
                                             : L("%d éléments sélectionnés", model.selection.count))
                    .font(.system(size: 13 * zoom))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

struct ItemDetail: View {
    @ObservedObject var item: QueueItem
    @EnvironmentObject var model: AppModel
    @AppStorage(Zoom.key) private var zoom = 1.0
    @State private var scripts: String?
    @State private var loadingScripts = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10 * zoom) {
                HStack(spacing: 10 * zoom) {
                    Image(nsImage: item.icon).resizable().frame(width: 40 * zoom, height: 40 * zoom)
                    VStack(alignment: .leading, spacing: 2 * zoom) {
                        Text(item.displayName).font(.system(size: 15 * zoom, weight: .semibold))
                        Text(item.typeLabel).foregroundStyle(.secondary)
                    }
                }
                row("Fichier", item.url.path)
                row("Taille du fichier", formatBytes(item.fileSize))

                ForEach(item.payloads) { p in
                    Divider()
                    Text(p.name).font(.system(size: 13 * zoom, weight: .semibold))
                    row("Identifiant", p.identifier)
                    row("Version", p.version)
                    row("Déjà installé", p.installedVersion ?? L("Non"))
                    row("Destination", p.kind == .app || p.kind == .plugin ? p.destination
                        : p.kind == .pkg ? L("Décidée par le paquet") : L("Décidée par l'installeur"))
                    row("Taille installée", formatBytes(p.sizeBytes))
                    row("Signature", p.trustDetail.isEmpty ? p.trust.label : "\(p.trust.label) — \(p.trustDetail)")
                    if p.packages.count > 1 {
                        row("Composants", p.packages.map { "\($0.id) \($0.version)" }.joined(separator: "\n"))
                    }
                }

                ForEach(item.notes, id: \.self) { note in
                    Label(note, systemImage: "info.circle").foregroundStyle(.secondary)
                }

                if item.payloads.contains(where: { $0.kind == .pkg && $0.hasScripts }) {
                    Divider()
                    HStack {
                        Label(L("Ce paquet exécute des scripts en root"), systemImage: "terminal")
                        Spacer()
                        if loadingScripts { ProgressView().controlSize(.small) }
                        Button(scripts == nil ? L("Les lire") : L("Masquer")) {
                            if scripts == nil { loadScripts() } else { scripts = nil }
                        }
                        .disabled(loadingScripts)
                    }
                    if let scripts { codeBlock(scripts) }
                }

                if let url = item.script {
                    Divider()
                    if model.isGrouped(item) {
                        // Le script du groupe se règle sur son en-tête, une seule fois pour tous.
                        Label(L("Script post-install"), systemImage: "terminal")
                            .font(.system(size: 13 * zoom, weight: .semibold))
                        Text(L("« %@ » est partagé par %d installeurs : il s'exécute une seule fois, après le dernier.",
                               url.lastPathComponent, model.members(of: url).count))
                            .foregroundStyle(.secondary)
                        Button(L("Voir le groupe")) { model.selectGroup(url) }
                    } else {
                        ScriptPanel(script: url, items: [item])
                    }
                }

                if !item.log.isEmpty {
                    Divider()
                    Text(L("Journal")).font(.system(size: 13 * zoom, weight: .semibold))
                    codeBlock(item.log)
                }
            }
            .font(.system(size: 12 * zoom))
            .padding(14 * zoom)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1 * zoom) {
            Text(L(title)).font(.system(size: 10.5 * zoom)).foregroundStyle(.secondary)
            Text(value.isEmpty ? "—" : value).textSelection(.enabled)
        }
    }

    private func codeBlock(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11 * zoom, design: .monospaced))
            .textSelection(.enabled)
            .padding(8 * zoom)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6 * zoom))
    }

    private func loadScripts() {
        if DemoData.isEnabled { scripts = DemoData.script; return }
        loadingScripts = true
        let targets = item.payloads.filter { $0.kind == .pkg && $0.hasScripts }.map(\.relativePath)
        let item = item
        DispatchQueue.global(qos: .userInitiated).async {
            var text = ""
            if let c = Container.open(item) {
                for rel in targets { text += Analyzer.scripts(of: c.root.appendingPathComponent(rel)) }
                c.close()
            }
            DispatchQueue.main.async {
                scripts = text.isEmpty ? L("Scripts illisibles.") : text
                loadingScripts = false
            }
        }
    }
}

// MARK: Détails d'un groupe et de son script

/// En-tête de groupe sélectionné : ses installeurs, puis le script qu'ils partagent.
struct GroupDetail: View {
    let script: URL
    @EnvironmentObject var model: AppModel
    @AppStorage(Zoom.key) private var zoom = 1.0

    var body: some View {
        let members = model.members(of: script)
        ScrollView {
            VStack(alignment: .leading, spacing: 10 * zoom) {
                HStack(spacing: 10 * zoom) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 30 * zoom)).foregroundStyle(.secondary)
                        .frame(width: 40 * zoom, height: 40 * zoom)
                    VStack(alignment: .leading, spacing: 2 * zoom) {
                        Text(AppModel.groupName(script)).font(.system(size: 15 * zoom, weight: .semibold))
                        Text(L("Groupe de %d installeurs", members.count)).foregroundStyle(.secondary)
                    }
                }
                Text(L("Ces installeurs partagent un script : il s'exécute une seule fois, après le dernier d'entre eux."))
                    .foregroundStyle(.secondary)
                ForEach(members) { MemberRow(item: $0, zoom: zoom) }
                Divider()
                ScriptPanel(script: script, items: members)
            }
            .font(.system(size: 12 * zoom))
            .padding(14 * zoom)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct MemberRow: View {
    @ObservedObject var item: QueueItem
    let zoom: Double

    var body: some View {
        HStack(spacing: 6 * zoom) {
            Image(nsImage: item.icon).resizable().frame(width: 16 * zoom, height: 16 * zoom)
            Text(item.displayName).lineLimit(1).truncationMode(.middle)
            Spacer()
            switch item.state {
            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
            case .running: ProgressView().controlSize(.small)
            default: if !item.enabled { Text(L("Laissé de côté")).foregroundStyle(.tertiary) }
            }
        }
    }
}

/// Script de post-installation : ce qu'il est, avec quels droits il tourne, ce qu'il a écrit.
struct ScriptPanel: View {
    let script: URL
    /// Installeurs qui portent ce script ; le premier donne son état et sa sortie.
    let items: [QueueItem]
    @EnvironmentObject var model: AppModel
    @AppStorage(Zoom.key) private var zoom = 1.0
    @State private var source: String?

    var body: some View {
        if let first = items.first { content(first) }
    }

    @ViewBuilder private func content(_ first: QueueItem) -> some View {
        Label(L("Script post-install"), systemImage: "terminal").font(.system(size: 13 * zoom, weight: .semibold))
        row("Fichier", script.path)
        row("Interpréteur", DemoData.isEnabled ? "/bin/bash" : PostScript.interpreter(for: script).joined(separator: " "))
        row("Exécution", items.count > 1 ? L("Une seule fois, après toutes les installations, si celles du groupe réussissent")
                                         : L("Après toutes les installations, si celle-ci réussit"))
        invocationList
        HStack {
            Button(source == nil ? L("Lire le script") : L("Masquer")) {
                if source != nil { source = nil }
                else { source = DemoData.isEnabled ? DemoData.postScript : PostScript.source(of: script) }
            }
            Button(L("Retirer")) { model.removeScript(for: Set(items.map(\.id))) }.disabled(model.running)
        }
        if let source { codeBlock(source) }
        ScriptOutput(item: first, zoom: zoom)
    }

    /// Exécutions du script : chacune avec ses droits et ses arguments.
    @ViewBuilder private var invocationList: some View {
        let runs = model.invocations(for: script)
        ForEach(runs.indices, id: \.self) { i in
            VStack(alignment: .leading, spacing: 4 * zoom) {
                HStack(spacing: 6 * zoom) {
                    Text(runs.count > 1 ? L("Exécution %d", i + 1) : L("Arguments"))
                        .font(.system(size: 10.5 * zoom)).foregroundStyle(.secondary)
                    Spacer()
                    if runs.count > 1 {
                        Button { model.removeInvocation(at: i, for: script) } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .help(L("Retirer cette exécution"))
                        .disabled(model.running)
                    }
                }
                TextField(L("--option valeur \"avec espaces\""), text: Binding(
                    get: { model.invocations(for: script).indices.contains(i) ? model.invocations(for: script)[i].arguments : "" },
                    set: { model.setArguments($0, at: i, for: script) }))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11 * zoom, design: .monospaced))
                    .disabled(model.running)
                Toggle(L("Exécuter en administrateur (root)"), isOn: Binding(
                    get: { model.invocations(for: script).indices.contains(i) && model.invocations(for: script)[i].root },
                    set: { model.setRoot($0, at: i, for: script) }))
                    .toggleStyle(.checkbox)
                    .disabled(model.running)
            }
        }
        if runs.count > 1 {
            Text(L("Les exécutions en administrateur passent d'abord, avec la demande de mot de passe du lot, puis celles en utilisateur. Si l'une échoue, les suivantes ne sont pas lancées."))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        Button { model.addInvocation(for: script) } label: {
            Label(L("Ajouter une exécution"), systemImage: "plus")
        }
        .disabled(model.running)
    }

    private func row(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1 * zoom) {
            Text(L(title)).font(.system(size: 10.5 * zoom)).foregroundStyle(.secondary)
            Text(value.isEmpty ? "—" : value).textSelection(.enabled)
        }
    }

    private func codeBlock(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11 * zoom, design: .monospaced))
            .textSelection(.enabled)
            .padding(8 * zoom)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6 * zoom))
    }
}

/// État et sortie du script, suivis en direct.
private struct ScriptOutput: View {
    @ObservedObject var item: QueueItem
    let zoom: Double

    var body: some View {
        if item.scriptState != .idle || !item.scriptLog.isEmpty {
            HStack(spacing: 6 * zoom) {
                Text(L("Sortie du script")).font(.system(size: 13 * zoom, weight: .semibold))
                switch item.scriptState {
                case .waiting: Text(L("En attente")).foregroundStyle(.secondary)
                case .running: ProgressView().controlSize(.small)
                case .done: Label(L("Terminé"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                case .failed: Label(L("Échec"), systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                case .skipped: Text(L("Non exécuté")).foregroundStyle(.secondary)
                case .idle: EmptyView()
                }
            }
            .padding(.top, 4 * zoom)
            if !item.scriptLog.isEmpty {
                Text(item.scriptLog)
                    .font(.system(size: 11 * zoom, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8 * zoom)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6 * zoom))
            }
        }
    }
}
