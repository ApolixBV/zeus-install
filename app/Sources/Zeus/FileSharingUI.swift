import AppKit
import Foundation

/// Zeus > Shared Files…: what the shared file policy does on this Mac and the choices that it leaves (`FileSharing`), as questions
/// in the style of the other mode questions. The automatic steps run without a question; the choices that remain are Turn Off Isolation, Go Back and the copy of the old vault's files.
final class FileSharingMenu: NSObject {
    static let shared = FileSharingMenu()
    private var delegate: AppDelegate? { NSApp.delegate as? AppDelegate }

    static func install(in menu: NSMenu) {
        let item = menu.addItem(withTitle: "Shared Files…", action: #selector(show(_:)), keyEquivalent: "")
        item.target = shared
    }

    @objc func show(_ sender: Any?) {
        FileSharing.shared.refresh { [weak self] in self?.showNow() }
    }

    private func showNow() {
        let sharing = FileSharing.shared
        let alert = NSAlert()
        var actions: [() -> Void] = []
        switch sharing.status {
        case .unchecked:
            alert.messageText = "Shared files are being checked"
            alert.informativeText = "Try again in a moment."
        case let .off(reason):
            alert.messageText = "Shared files are off"
            alert.informativeText = reason + "\n\nEU and Standard tabs keep their own file rules until both Zeus and Zeus Editor are up to date."
        case .needsIsolationChoice:
            alert.messageText = "Share cleared files between EU and Standard?"
            alert.informativeText = "This Mac runs EU with isolation: EU data is in the encrypted EU vault and reaches Standard only through a handover.\n\n"
                + "Zeus and Zeus Editor can now share the files that Zeus has cleared for Standard, so an EU tab and a Standard tab read the same saved file. "
                + "Turning isolation off stops the vault and the handover for new chats. Files that Standard can read are then no longer guaranteed to stay in the EU. "
                + "EU chats keep running on Google Vertex AI in the EU.\n\n"
                + "Your encrypted vault stays as it is, nothing is deleted, and you can go back. Close every Zeus tab first; the change starts after you quit and reopen Zeus."
            alert.addButton(withTitle: "Turn Off Isolation")
            alert.addButton(withTitle: "Not Now")
            actions = [{ [weak self] in self?.retire() }, {}]
        case .waitingForRestart:
            alert.messageText = "Shared files start after a restart"
            alert.informativeText = "Quit and reopen Zeus. A chat keeps the file policy that it started with, so open tabs are not changed."
        case .active:
            alert.messageText = "Shared files are on"
            alert.informativeText = "EU and Standard tabs of a project read the same cleared files that were saved to it. EU chats still run on Google Vertex AI in the EU, "
                + "and an EU chat never continues in Standard."
            if EUVault.shared.exists {
                alert.informativeText += "\n\nThe old EU vault is still encrypted on this Mac. Zeus copies the files that it clears into the shared project files "
                    + "once after the switch. You can copy again here; a file that Zeus holds is never copied."
                alert.addButton(withTitle: "Copy Cleared Legacy Files…")
                actions.append { [weak self] in self?.startCopy() }
            }
        }
        // A way back is offered while the app's undo record exists, except at the consent question (an older Editor can read as off, a restart can be due).
        if sharing.canRollback, sharing.status != .needsIsolationChoice {
            alert.addButton(withTitle: "Go Back to Isolated EU…")
            actions.append { [weak self] in self?.confirmRollback() }
        }
        if actions.isEmpty || sharing.status != .needsIsolationChoice {
            alert.addButton(withTitle: actions.isEmpty ? "OK" : "Close")
            actions.append {}
        }
        Trace.log("file sharing: dialog: \(alert.messageText) buttons: \(alert.buttons.map(\.title))")
        delegate?.ask(alert) { response in
            let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            if actions.indices.contains(index) { actions[index]() }
        }
    }

    private func retire() {
        FileSharing.shared.retireIsolation { [weak self] failure in
            self?.report(failure, done: "Isolation is off", text: "Quit and reopen Zeus to finish. The EU vault stays encrypted on this Mac.", failed: "Isolation was not turned off")
        }
    }

    private func confirmRollback() {
        let alert = NSAlert()
        alert.messageText = "Go back to isolated EU?"
        alert.informativeText = "New EU chats use the EU vault and the handover again, and shared files stop. Files already copied to a project stay there. "
            + "Close every Zeus tab first."
        alert.addButton(withTitle: "Go Back")
        alert.addButton(withTitle: "Cancel")
        Self.afterSheet { [weak self] in self?.delegate?.ask(alert) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            FileSharing.shared.rollback { failure in
                self?.report(failure, done: "Isolated EU is back", text: "Quit and reopen Zeus so every tab starts with it.", failed: "Isolated EU was not turned back on")
            }
        } }
    }

    /// A question that follows another one starts after the first sheet is gone: `ask` skips a window that still has a sheet and
    /// would otherwise open a modal question.
    private static func afterSheet(_ body: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: body)
    }

    private func report(_ failure: String?, done: String, text: String, failed: String) {
        let alert = NSAlert()
        alert.messageText = failure == nil ? done : failed
        alert.informativeText = failure ?? text
        alert.addButton(withTitle: "OK")
        Trace.log("file sharing: notice: \(alert.messageText)")
        Self.afterSheet { [weak self] in self?.delegate?.ask(alert) { _ in } }
    }

    /// Copies the cleared files of the old vault: Touch ID opens it, and a notice says the result when the vault is locked again.
    func startCopy() {
        if let refusal = LegacyReview.refusal() {
            report(refusal, done: "", text: "", failed: "The copy can not start")
            return
        }
        LegacyReview.shared.begin { [weak self] outcome, words in
            switch outcome {
            case .copied: self?.report(nil, done: "Legacy files copied", text: words, failed: "")
            case .refused: self?.report(words, done: "", text: "", failed: "The copy can not start")
            case .failed: self?.report(words, done: "", text: "", failed: "The copy did not finish")
            }
        }
    }
}

/// The one line on screen while a chat waits for the copy of the old vault's cleared files.
enum CopyWaitNote {
    private static var panel: NSPanel?

    static func show() {
        guard panel == nil else { return }
        let label = NSTextField(labelWithString: "The old EU vault is open for a review of its files from Zeus. Your chat opens when it is done.")
        label.sizeToFit()
        label.frame.origin = NSPoint(x: 24, y: 20)
        let note = NSPanel(contentRect: NSRect(x: 0, y: 0, width: label.frame.width + 48, height: 60), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        note.title = "Zeus"
        note.isReleasedWhenClosed = false
        note.contentView?.addSubview(label)
        note.center()
        Front.show(note)
        panel = note
        Trace.log("legacy review: wait note shown")
    }

    static func close() {
        panel?.close()
        panel = nil
    }
}

#if DEBUG
/// Debug builds, for the tests of app/test/sim/share.sh (the actions of the test hook in AppDelegate).
enum ShareTestActions {
    /// Buttons for the next questions that open as modal alerts (no chat window is open): a modal loop does not take the test's own
    /// notifications, so the app presses them itself, one per question, in order.
    private static var modalAnswers: [Int] = []

    private static var pump: Timer?

    private static func pumpModalAnswers() {
        pump?.invalidate()
        guard !modalAnswers.isEmpty else { return }
        // A modal loop runs only the timers of its own modes.
        let timer = Timer(timeInterval: 0.5, repeats: true) { timer in
            guard !modalAnswers.isEmpty else { timer.invalidate(); return }
            guard NSApp.modalWindow != nil else { return }
            let index = modalAnswers.removeFirst()
            Trace.log("test alert: modal -> \(index)")
            NSApp.stopModal(withCode: NSApplication.ModalResponse(rawValue: 1000 + index))
            if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                              windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                NSApp.postEvent(event, atStart: false)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .modalPanel)
        pump = timer
    }

    static func handle(_ action: String, _ argument: String) {
        switch action {
        case "test-share-state":
            Trace.log("file sharing state: \(FileSharing.trace(FileSharing.shared.status)) rollback=\(FileSharing.shared.canRollback) profile-isolated=\(EUProfile.isolated)")
        case "test-share-refresh": FileSharing.shared.refresh()
        case "test-share-dialog": FileSharingMenu.shared.show(nil)
        case "test-modal-answers":
            modalAnswers = argument.split(separator: ",").compactMap { Int($0) }
            pumpModalAnswers()
        case "test-legacy-copy": FileSharingMenu.shared.startCopy()
        case "test-legacy-state":
            let model = LegacyReview.shared
            Trace.log("legacy review state: phase=\(model.phase) open=\(LegacyReview.isOpen) message=\((model.message ?? "-").replacingOccurrences(of: "\n", with: " | ")) files=\(model.files.map { "\($0.key)=\(LegacyReview.trace($0.state))" })")
        default: break
        }
    }
}
#endif
