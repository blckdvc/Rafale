import AppKit
import CoreServices
import Foundation

/// Fin de lot : certains paquets ne sont terminés qu'après un redémarrage (ou une fermeture
/// de session). Rafale ne le fait jamais seul ; il le propose une fois le lot fini.
enum Restart {
    /// Texte court pour le résumé du lot.
    static func pending(_ action: RestartAction) -> String {
        switch action {
        case .none: return ""
        case .logout: return L("fermeture de session requise")
        case .restart: return L("redémarrage requis")
        case .shutdown: return L("extinction requise")
        }
    }

    /// Demande à l'utilisateur, puis transmet à la fenêtre de connexion de macOS, qui laisse
    /// chaque app enregistrer ses documents (et annuler si l'une refuse de quitter).
    @MainActor
    static func offer(_ action: RestartAction) {
        guard action != .none else { return }
        let alert = NSAlert()
        switch action {
        case .logout:
            alert.messageText = L("Fermer la session pour terminer l'installation ?")
            alert.addButton(withTitle: L("Fermer la session"))
        case .shutdown:
            alert.messageText = L("Éteindre le Mac pour terminer l'installation ?")
            alert.addButton(withTitle: L("Éteindre"))
        default:
            alert.messageText = L("Redémarrer le Mac pour terminer l'installation ?")
            alert.addButton(withTitle: L("Redémarrer"))
        }
        alert.informativeText = L("Un paquet du lot le demande. Les apps ouvertes pourront enregistrer leurs documents avant.")
        alert.addButton(withTitle: L("Plus tard"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if let error = send(action) {
            let failed = NSAlert()
            failed.messageText = L("macOS a refusé la demande")
            failed.informativeText = error
            failed.runModal()
        }
    }

    /// Code Apple Event d'une action de la fenêtre de connexion (« rest », « shut », « rlgo »).
    static func eventID(for action: RestartAction) -> AEEventID? {
        switch action {
        case .none: return nil
        case .logout: return fourCC("rlgo")
        case .restart: return fourCC("rest")
        case .shutdown: return fourCC("shut")
        }
    }

    static func fourCC(_ code: String) -> FourCharCode {
        code.utf8.prefix(4).reduce(0) { $0 << 8 | FourCharCode($1) }
    }

    /// Envoie l'événement à loginwindow, comme le menu Pomme. Rend le message d'erreur s'il échoue.
    private static func send(_ action: RestartAction) -> String? {
        guard let id = eventID(for: action) else { return nil }
        let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.loginwindow")
        let event = NSAppleEventDescriptor(eventClass: fourCC("aevt"), eventID: id, targetDescriptor: target,
                                           returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        do {
            _ = try event.sendEvent(options: [.noReply], timeout: 10)
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}
