import AppKit
import Foundation

/// Zeus > Shared Files…: what the shared file policy does on this Mac and the choices that it leaves (`FileSharing`), as questions
/// in the style of the other mode questions. Each change of the policy asks first and says what it keeps and what it gives up.
final class FileSharingMenu: NSObject {
    static let shared = FileSharingMenu()
    private var window: LegacyReviewWindowController?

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
                alert.informativeText += "\n\nThe old EU vault is still encrypted on this Mac. You can review its files one by one and copy the ones that Zeus clears."
                alert.addButton(withTitle: "Review Legacy Files…")
                actions.append { [weak self] in self?.openReview() }
            }
            if sharing.canRollback {
                alert.addButton(withTitle: "Go Back to Isolated EU…")
                actions.append { [weak self] in self?.confirmRollback() }
            }
        }
        alert.addButton(withTitle: actions.isEmpty ? "OK" : "Close")
        actions.append {}
        Trace.log("file sharing: dialog: \(alert.messageText)")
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

    /// Opens the review window and starts the review: Touch ID opens the old vault.
    func openReview() {
        if let refusal = LegacyReview.refusal() {
            report(refusal, done: "", text: "", failed: "The review can not start")
            return
        }
        let controller = LegacyReviewWindowController(model: LegacyReview.shared)
        controller.onClosed = { [weak self] in self?.window = nil }
        window = controller
        Front.show(controller.window)
        Front.activate()
        LegacyReview.shared.begin()
    }

    func closeReview() { window?.window?.close() }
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
        let parts = argument.split(separator: " ").map(String.init)
        switch action {
        case "test-share-state":
            Trace.log("file sharing state: \(FileSharing.trace(FileSharing.shared.status)) rollback=\(FileSharing.shared.canRollback) profile-isolated=\(EUProfile.isolated)")
        case "test-share-refresh": FileSharing.shared.refresh()
        case "test-share-dialog": FileSharingMenu.shared.show(nil)
        case "test-modal-answers":
            modalAnswers = argument.split(separator: ",").compactMap { Int($0) }
            pumpModalAnswers()
        case "test-share-refresh": FileSharing.shared.refresh()
        // "test-share-dialog:<n>" answers a question that opens as a modal alert (no chat window is open) with button n: a modal
        // loop does not take the test's own notifications, so the app presses the button itself.
        case "test-share-dialog":
            FileSharingMenu.shared.show(nil)
            if let index = Int(argument) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    guard NSApp.modalWindow != nil else { Trace.log("file sharing: no modal question to answer"); return }
                    Trace.log("test alert: modal -> \(index)")
                    NSApp.stopModal(withCode: NSApplication.ModalResponse(rawValue: 1000 + index))
                    if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                                      windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                        NSApp.postEvent(event, atStart: false)
                    }
                }
            }
        case "test-legacy-open": FileSharingMenu.shared.openReview()
        case "test-legacy-close": FileSharingMenu.shared.closeReview()
        case "test-legacy-review": if parts.count == 2 { LegacyReview.shared.review(parts[0], parts[1]) }
        case "test-legacy-approve": if parts.count == 2 { LegacyReview.shared.approve(parts[0], parts[1]) }
        case "test-legacy-state":
            let model = LegacyReview.shared
            Trace.log("legacy review state: phase=\(model.phase) open=\(LegacyReview.isOpen) message=\(model.message ?? "-") files=\(model.files.map { "\($0.key)=\(LegacyReview.trace($0.state))" })")
        default: break
        }
    }
}
#endif
