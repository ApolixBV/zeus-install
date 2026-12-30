import AppKit

/// The mode of the tabs: the `Standard | EU` switch of a tab, the kept tabs of a start in their modes, the EU start (the EU
/// vault with isolation, the EU setup), the questions of the chat windows, and the handover window.
extension AppDelegate {
    /// The `Standard | EU` control of the title bar, for the selected tab. A switch asks first (a new chat of the
    /// other mode in this tab; from EU it offers the handover first), opens the EU vault for EU (Touch ID), checks the tab
    /// as a close does, then ends the tab's session and starts a new chat of the other mode in the same tab
    /// (`ChatTab.switchSession`). The other tabs keep running, in their own modes. EU needs its setup on this Mac first.
    /// `afterRelease`: the user clicked Switch to Standard after a release in the handover window; the switch does not
    /// ask again. No switch goes to Standard while Standard is closed to this person (`StandardAccess`).
    func switchTab(_ tab: ChatTab, to target: ZeusMode, afterRelease: Bool = false) {
        guard target != tab.mode, !tab.isSwitching, !lifecycle.app.blocksSessions, !openingEU, chatTabs.contains(where: { $0 === tab }) else {
            refreshModeViews()
            return
        }
        if target == .standard, StandardAccess.shared.closed {
            Trace.log("tab mode: \(tab.session.pid) switch to standard refused: Standard is closed to this person")
            refreshModeViews()
            return
        }
        if target == .eu {
            let missing = EUSetup.missing()
            if !missing.isEmpty { askForEUSetup(missing); return }
        }
        guard tab.beginSwitch() else { refreshModeViews(); return }
        refreshModeViews()
        if afterRelease, target == .standard {
            Trace.log("tab mode: \(tab.session.pid) switch to standard after a release")
            checkTabBeforeSwitch(tab, to: target)
            return
        }
        Trace.log("tab mode: \(tab.session.pid) switch to \(target.rawValue) asked")
        let alert = NSAlert()
        let isolated = EUProfile.isolated
        if target == .eu {
            alert.messageText = "Start a new EU chat in this tab?"
            var text = "The Standard chat of this tab ends and stays in your Standard history. The new chat runs Claude on Google "
                + (isolated ? "Vertex AI in the EU. Its chats and EU data stay in the EU vault, which Touch ID opens. Your other tabs keep running."
                    : "Vertex AI in the EU, with your Google Cloud account. Your other tabs keep running.")
            if isolated, !Preferences.euClipboardNoteShown {
                text += "\n\nThe clipboard is shared by Standard and EU tabs. Do not paste EU data into a Standard tab."
            }
            alert.informativeText = text
            alert.addButton(withTitle: "Start EU Chat")
            alert.addButton(withTitle: "Cancel")
        } else if isolated {
            alert.messageText = "Start a new Standard chat in this tab?"
            alert.informativeText = "The EU chat of this tab ends and stays in your EU history; Standard tabs can not read it. "
                + "To give EU work to Standard, hand it over first: you check a summary and its files, and you release them."
            alert.addButton(withTitle: "Start Standard Chat")
            alert.addButton(withTitle: "Hand Over First…")
            alert.addButton(withTitle: "Cancel")
        } else {
            alert.messageText = "Start a new Standard chat in this tab?"
            alert.informativeText = "The EU chat of this tab ends and stays in your chat history. The new chat runs Claude on your "
                + "Claude account. Your other tabs keep running."
            alert.addButton(withTitle: "Start Standard Chat")
            alert.addButton(withTitle: "Cancel")
        }
        ask(alert, on: tab.host?.window) { [weak self, weak tab] response in
            guard let self, let tab else { return }
            if isolated, target == .standard, response == .alertSecondButtonReturn {
                self.endSwitch(tab, "handover first")
                self.showHandover(from: tab)
                return
            }
            guard response == .alertFirstButtonReturn else { self.endSwitch(tab, "cancelled"); return }
            guard target == .eu else { self.checkTabBeforeSwitch(tab, to: target); return }
            // The vault opens before the Standard chat ends: without it, the tab stays Standard.
            self.openEU(standardFallback: false) { ready in
                if ready { self.checkTabBeforeSwitch(tab, to: target) } else { self.endSwitch(tab, "eu vault not opened") }
            }
        }
    }

    /// Opens the kept tabs of an app start, each in its own mode. EU tabs need the EU vault: it opens first (Touch ID),
    /// and its EU record fills the places of the EU tabs. When the vault stays locked, only the Standard tabs open, and the
    /// user sees why; a record without a Standard tab then opens a new Standard tab. While Standard is closed to this person
    /// every tab opens in EU (`reopenTabs`), so the EU start comes first, and no Standard tab opens when it can not start.
    func reopen(_ restore: TabRestore) {
        if LegacyReview.shared.deferChat({ [weak self] in self?.reopen(restore) }) { return }
        let closed = StandardAccess.shared.closed
        guard restore.hasEU || closed else { reopenTabs(restore); return }
        let euReady = { [weak self] in
            guard let self else { return }
            let full = restore.merged(with: TabRestore.takeEU())
            Trace.log("restore: \(full.windows.flatMap(\.tabs).filter { $0.tabMode == .eu }.count) EU tabs ready")
            self.reopenTabs(full)
        }
        if euCanStart { euReady(); return }
        let standardOnly = restore.withoutEU
        openEU(standardFallback: !closed && standardOnly.tabCount == 0) { [weak self] ready in
            if ready { euReady(); return }
            Trace.log("restore: EU tabs not opened: \(closed ? "EU can not start, and Standard is closed" : "the EU vault stays locked")")
            if closed { Self.hold(restore, full: false) } else if standardOnly.tabCount > 0 { self?.reopenTabs(standardOnly) }
        }
    }

    /// New tabs asked for that wait for the access answer (`whenAccessAnswered`).
    static var chatsAsked = 0

    /// Runs `start` once the access answer is in (`StandardAccess.refresh`), which can take seconds with the list on. While no
    /// tab is open, a repeated plain request in that time (`once`, such as a second Dock click) opens no second tab; a banner
    /// click waits for the tab that opens and shows its run there (`showAutomationRun`, `pendingAutomationShow`).
    func whenAccessAnswered(once: Bool, _ start: @escaping () -> Void) {
        guard !(once && chatTabs.isEmpty && Self.chatsAsked > 0) else { Trace.log("new chat: one is on its way already"); return }
        Self.chatsAsked += 1
        StandardAccess.shared.refresh(.checkWhenStale) { [weak self] in
            Self.chatsAsked -= 1
            start()
            guard let self, Self.chatsAsked == 0, let pending = self.pendingAutomationShow else { return }
            self.pendingAutomationShow = nil
            self.showAutomationRun(automation: pending.automation, run: pending.run, euOnly: pending.euOnly)
        }
    }

    /// Kept tabs that could not open because Standard is closed and EU could not start yet (EU setup missing, EU vault
    /// locked); they wait here until the app quits. `take` removed their record, and after a failed update AppUpdate removed
    /// the EU record: `full` says the EU tabs are in this one, not only their places (`TabRestore.merged`).
    static var heldRestore: (restore: TabRestore, full: Bool)?

    static func hold(_ restore: TabRestore, full: Bool) {
        Trace.log("restore: \(restore.tabCount) tabs held until EU can start")
        heldRestore = (restore, full)
    }

    /// EU tabs can start now: the EU setup is there and, with isolation, the EU vault is open.
    var euCanStart: Bool { EUProfile.sessionsCanStart && EUSetup.missing().isEmpty }

    /// Open in a new tab (Settings > Integrations): a new tab next to `from` that continues its chat, in EU while Standard is
    /// closed. An EU start that can not run asks for the EU setup or the vault, as every other EU start does, and opens no
    /// tab: the old tab stays, and the next click works once EU can start.
    func openIntegrationTab(from: ChatTab, state: TabRestore.Tab) throws -> ChatTab? {
        guard !lifecycle.app.blocksSessions else { return nil }
        let mode = StandardAccess.shared.mode(from.mode)
        if mode == .eu, !euCanStart {
            openEU(standardFallback: false) { _ in }
            return nil
        }
        let session = try SessionManager.shared.start(mode: mode)
        Trace.log("session \(session.pid) started (\(session.mode.rawValue))")
        let tab = makeTab(session, restore: state)
        let host = from.host ?? keyChatWindow ?? chatWindows.last ?? makeChatWindow()
        host.add(tab)
        Front.show(host.window)
        return tab
    }

    /// Opens the held tabs (`heldRestore`) in place of a new tab, once EU can start or Standard is open again. False when
    /// there are none, or not yet.
    func reopenHeldTabs() -> Bool {
        guard let held = Self.heldRestore, euCanStart || !StandardAccess.shared.closed else { return false }
        Self.heldRestore = nil
        Trace.log("restore: the held tabs open now")
        if held.full { reopenTabs(held.restore) } else { reopen(held.restore) }
        return true
    }

    /// Opens the kept tabs in their windows, each in its own mode, with their sessions resumed. An EU tab opens only
    /// while the EU vault is open. While Standard is closed to this person, a Standard tab opens as an EU tab that resumes
    /// the same chat (simple EU shares the Claude Code folder of Standard); when the resume fails, it keeps a new EU chat.
    /// Then every tab is an EU tab: while EU can not start, all of them wait (`hold`), and the new tab asks for EU.
    func reopenTabs(_ restore: TabRestore) {
        if StandardAccess.shared.closed, !euCanStart {
            Self.hold(restore, full: true)
            if chatTabs.isEmpty { startChat(mode: .eu, opened: nil) }
            return
        }
        Trace.log("restore: \(restore.tabCount) tabs in \(restore.windows.count) windows")
        for saved in restore.windows.reversed() {
            let host = makeChatWindow()
            let frame = NSRectFromString(saved.frame)
            if frame.width > 0, frame.height > 0 { host.window?.setFrame(frame, display: false) }
            var selected: ChatTab?
            for kept in saved.tabs {
                var state = kept
                state.mode = StandardAccess.shared.mode(kept.tabMode)
                // An EU chat resumes only in an EU tab, and only with the EU vault open (`reopen`).
                guard state.tabMode == .standard || EUProfile.sessionsCanStart else { continue }
                do {
                    let session = try SessionManager.shared.start(mode: state.tabMode)
                    Trace.log("session \(session.pid) started (restore, \(session.mode.rawValue))")
                    let tab = makeTab(session, restore: state)
                    host.add(tab)
                    if state.selected { selected = tab }
                } catch {
                    Trace.log("session not started: \(error.localizedDescription)")
                }
            }
            if let selected { host.select(selected) }
            if host.tabs.isEmpty { host.window?.close() } else { Front.show(host.window) }
        }
        if chatTabs.isEmpty { startChat(mode: StandardAccess.shared.mode(.standard), opened: nil) }
    }

    /// EU sessions start only while the EU vault is open (`EUVault`): the EU Claude Code folder, the EU chats, and EU data
    /// are in it. This opens it after Touch ID, and makes it on the first use of EU mode; then it checks the EU setup in
    /// it (the Zeus plugins of EU mode). `completion(true)`: EU sessions can start. Otherwise the user sees why. With
    /// `standardFallback` (no chat window is open, as at an app start in EU mode), the app starts Standard mode first and
    /// shows why on its window, so that the user is never left without a window. `retrying`: as in `askForEUSetup`.
    func openEU(standardFallback: Bool, retrying tab: ChatTab? = nil, completion: @escaping (Bool) -> Void) {
        let missing = EUSetup.missing()
        if !missing.isEmpty { askForEUSetup(missing, standardFallback: standardFallback, retrying: tab); completion(false); return }
        // Simple EU (no isolation): EU tabs start like Standard tabs, with no EU vault.
        guard EUProfile.isolated else { completion(true); return }
        guard !openingEU else { completion(false); return }
        openingEU = true
        let creating = !EUVault.shared.exists && !EUVault.shared.isMounted
        Trace.log("mode: eu vault \(creating ? "create" : "unlock") asked")
        EUVault.shared.open { [weak self] result in
            guard let self else { return }
            self.openingEU = false
            switch result {
            case .success:
                let inVault = EUSetup.missingInVault()
                if inVault.isEmpty { completion(true); return }
                self.askForEUSetup(inVault, standardFallback: standardFallback, retrying: tab)
                completion(false)
            case let .failure(failure):
                Trace.log("mode: eu vault not opened: \(failure.traceName)")
                let alert = NSAlert()
                alert.messageText = creating ? "Zeus could not make the EU vault" : "EU mode can not start"
                var text = failure.localizedDescription
                if failure == .folderNotEmpty { text += " Move those files out of ~/.zeus/eu, then try again." }
                text += "\n\nEU mode needs the vault: it keeps the EU chats and EU data encrypted on this Mac."
                if standardFallback {
                    // No window: Standard starts, and the message shows on its window. The mode switch tries EU again.
                    self.useStandardInstead()
                    alert.informativeText = text + " Zeus opened a Standard tab; switch it to EU to try again."
                    alert.addButton(withTitle: "OK")
                    self.ask(alert) { _ in }
                    completion(false)
                    return
                }
                alert.informativeText = text
                alert.addButton(withTitle: "Try Again")
                alert.addButton(withTitle: "Cancel")
                self.ask(alert) { response in
                    if response == .alertFirstButtonReturn {
                        self.openEU(standardFallback: standardFallback, retrying: tab, completion: completion)
                        return
                    }
                    completion(false)
                }
            }
        }
    }

    /// No chat window is open and an EU tab can not start: a Standard tab opens, so a window shows.
    private func useStandardInstead() {
        guard !StandardAccess.shared.closed else { Trace.log("mode: no standard instead of eu: Standard is closed"); return }
        Trace.log("mode: standard instead of eu")
        ZeusMode.lastUsed = .standard
        // At once, not through `newChat`: the question that follows needs this tab's window.
        startChat(mode: StandardAccess.shared.mode(.standard), opened: nil)
    }

    /// Like a close: a tab where Zeus works or that has unsent text asks once more.
    private func checkTabBeforeSwitch(_ tab: ChatTab, to target: ZeusMode) {
        tab.closeState { [weak self, weak tab] reason in
            DispatchQueue.main.async {
                guard let self, let tab else { return }
                guard let reason else { self.performSwitch(tab, to: target); return }
                Trace.log("tab mode: switch deferred: \(reason)")
                let alert = NSAlert()
                alert.messageText = "This tab is not safe to switch"
                alert.informativeText = "\(tab.tabName.title): \(ChatTab.closeSummary(for: reason)).\n\nIf you switch now, Zeus stops in this tab."
                alert.addButton(withTitle: "Switch Anyway")
                alert.addButton(withTitle: "Cancel")
                self.ask(alert, on: tab.host?.window) { response in
                    if response == .alertFirstButtonReturn { self.performSwitch(tab, to: target) } else { self.endSwitch(tab, "cancelled") }
                }
            }
        }
    }

    /// Starts the session of the other mode and gives it to the tab; the tab ends its old session.
    /// `keepRestore`: the tab resumes its kept chat, draft and project in the new session (`askAccessAfterStart`, `retry`).
    private func performSwitch(_ tab: ChatTab, to target: ZeusMode, keepRestore: Bool = false) {
        guard chatTabs.contains(where: { $0 === tab }) else { endSwitch(tab, "tab closed"); return }
        guard target == .standard || EUProfile.sessionsCanStart else { endSwitch(tab, "eu vault locked"); return }
        guard target == .eu || !StandardAccess.shared.closed else { endSwitch(tab, "standard closed"); return }
        guard !LegacyReview.shared.deferChat({ [weak self] in self?.performSwitch(tab, to: target, keepRestore: keepRestore) }) else { return }
        do {
            let session = try SessionManager.shared.start(mode: target, project: keepRestore ? tab.keptProjectWithoutChat : nil)
            Trace.log("session \(session.pid) started (\(session.mode.rawValue))")
            if target == .eu, !keepRestore, EUProfile.isolated { Preferences.euClipboardNoteShown = true }
            if handoverTab === tab, target == .standard { handoverWindow?.window?.close() }
            let oldPID = tab.session.pid
            tab.switchSession(to: session, keepRestore: keepRestore)
            if tab.host?.selectedTab === tab { ZeusMode.lastUsed = target }
            // The trace names the tab by the session that it had when the switch was asked.
            endSwitch(tab, "now \(target.rawValue)", pid: oldPID)
        } catch {
            endSwitch(tab, "not started")
            Trace.log("session not started: \(error.localizedDescription)")
            let alert = NSAlert()
            alert.messageText = "Zeus cannot start"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "OK")
            ask(alert, on: tab.host?.window) { _ in }
        }
    }

    /// A start of a tab ended, running or failed: the app asks Zeus again, because zeus's own start can bring the Standard
    /// access list with its workspace update after the app read it. A Standard start that failed while Standard is now
    /// closed (zeus refused --standard) starts again in EU in the same tab, on its kept chat.
    func askAccessAfterStart(_ tab: ChatTab, failed: Bool) {
        StandardAccess.shared.refresh(.checkWhenStale) { [weak self, weak tab] in
            // The tab's start must still be failed after the answer: a Try again in that time may have started it already.
            guard let self, let tab, failed, tab.lifecycle.phase == .failed, tab.mode == .standard, StandardAccess.shared.closed,
                  !self.lifecycle.app.blocksSessions, self.chatTabs.contains(where: { $0 === tab }), EUSetup.missing().isEmpty,
                  tab.beginSwitch() else { return }
            Trace.log("tab mode: \(tab.session.pid) standard start failed, and Standard is closed: the tab starts again in EU")
            self.refreshModeViews()
            self.openEU(standardFallback: false, retrying: tab) { ready in
                if ready { self.performSwitch(tab, to: .eu, keepRestore: true) } else { self.endSwitch(tab, "eu vault not opened") }
            }
        }
    }

    /// Try again, or a finished Google sign-in, on a tab whose start failed: the same tab starts again, in EU while Standard
    /// is closed, and resumes its kept chat, draft and project (a restored tab), so nothing it had is lost. The ask checks
    /// GitHub, so a grant or a network that came back counts at once.
    func retry(_ tab: ChatTab) {
        let epoch = tab.lifecycle.epoch
        StandardAccess.shared.refresh(.check) { [weak self, weak tab] in
            // The failed page keeps its buttons while the answer comes: an earlier click, or a sign-in, may have moved
            // the tab on, and a second start would stop the session that the first one gave it.
            guard let self, let tab, tab.lifecycle.isCurrent(epoch), tab.lifecycle.activity == .noSession,
                  !self.lifecycle.app.blocksSessions, !self.openingEU, self.chatTabs.contains(where: { $0 === tab }) else { return }
            let mode = StandardAccess.shared.mode(tab.mode)
            if mode == .eu {
                let missing = EUSetup.missing()
                if !missing.isEmpty { self.askForEUSetup(missing, retrying: tab); return }
            }
            guard tab.beginSwitch() else { return }
            Trace.log("tab mode: \(tab.session.pid) retry in \(mode.rawValue)")
            self.refreshModeViews()
            guard mode == .eu else { self.performSwitch(tab, to: mode, keepRestore: true); return }
            self.openEU(standardFallback: false, retrying: tab) { ready in
                if ready { self.performSwitch(tab, to: .eu, keepRestore: true) } else { self.endSwitch(tab, "eu vault not opened") }
            }
        }
    }

    private func endSwitch(_ tab: ChatTab, _ reason: String, pid: pid_t? = nil) {
        Trace.log("tab mode: \(pid ?? tab.session.pid) switch \(reason)")
        tab.endSwitch()
        refreshModeViews()
    }

    private func refreshModeViews() {
        chatWindows.forEach { $0.modeChanged() }
    }

    /// `standardFallback`: no chat window is open; Standard starts first, and the question shows on its window.
    /// `retrying`: a failed tab that starts again when the setup ends, in place of a new chat.
    func askForEUSetup(_ missing: [String], standardFallback: Bool = false, retrying tab: ChatTab? = nil) {
        Trace.log("mode: EU setup missing: \(missing.joined(separator: ", "))")
        if standardFallback { useStandardInstead() }
        let alert = NSAlert()
        alert.messageText = "EU mode needs a one-time setup on this Mac"
        alert.informativeText = "Missing: \(missing.joined(separator: ", ")).\n\nThe Zeus setup installs them, the same on every Mac. "
            + "Then start the EU chat again."
        alert.addButton(withTitle: "Run the Zeus Setup")
        alert.addButton(withTitle: "Cancel")
        ask(alert) { [weak self, weak tab] response in
            self?.refreshModeViews()
            if response == .alertFirstButtonReturn { self?.showSetup(tab) }
        }
    }

    /// A Vertex error in an EU chat (zeus-editor `eu-error`): the same words as the EU start check, once per error.
    func showEUError(_ words: String, in tab: ChatTab) {
        guard openAlert == nil, let window = tab.host?.window, window.attachedSheet == nil else {
            Trace.log("eu error: not shown, another question shows")
            return
        }
        let alert = NSAlert()
        alert.messageText = "EU chat: Google Cloud refused the request"
        alert.informativeText = words
        alert.addButton(withTitle: "OK")
        Trace.log("eu error shown: \(words)")
        ask(alert, on: window) { _ in }
    }

    /// Shows a question as a sheet on a chat window without a sheet (the front one first), or alone without one.
    func ask(_ alert: NSAlert, on preferred: NSWindow? = nil, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        let candidates = [preferred, keyChatWindow?.window] + chatWindows.reversed().map(\.window)
        guard let window = candidates.compactMap({ $0 }).first(where: { $0.isVisible && $0.attachedSheet == nil }) else {
            openAlert = alert
            Front.activate()
            let response = alert.runModal()
            openAlert = nil
            completion(response)
            return
        }
        openAlert = alert
        Front.show(window)
        Front.activate()
        Front.beginSheet(alert, for: window) { [weak self] response in
            if self?.openAlert === alert { self?.openAlert = nil }
            completion(response)
        }
    }

    /// The EU data access switch of the title bar: only the user turns it on, after this question, and the app (not Claude)
    /// runs Zeus. Off needs no question.
    func setEUDataAccess(project: String, on: Bool) {
        guard EUProfile.isolated, chatTabs.contains(where: { $0.mode == .eu && !$0.isSwitching }) else { refreshModeViews(); return }
        let apply = { [weak self] in
            Trace.log("eu access: \(project) \(on ? "on" : "off") asked")
            EUDataAccess.shared.set(project, on: on) { error in
                Trace.log("eu access: \(project) \(error == nil ? (on ? "on" : "off") : "failed")")
                guard let self, let error else { return }
                let alert = NSAlert()
                alert.messageText = "EU data access did not change"
                alert.informativeText = error
                alert.addButton(withTitle: "OK")
                self.ask(alert) { _ in }
            }
        }
        guard on else { apply(); return }
        let alert = NSAlert()
        alert.messageText = "Turn on EU data access for \(project)?"
        alert.informativeText = "Zeus can then read client data rows of \(project) in EU mode: SQL results, data profiles, and research "
            + "results, and it can write row files into the project's out folder. The data stays in EU mode, on Google Vertex AI in the EU. "
            + "Only you can turn it on or off, here; Zeus can not. Tell Zeus in the chat when you turned it on."
        alert.addButton(withTitle: "Turn On")
        alert.addButton(withTitle: "Cancel")
        ask(alert) { response in
            if response == .alertFirstButtonReturn { apply() } else { Trace.log("eu access: \(project) on cancelled") }
        }
    }

    /// The handover window (with an EU tab only), from the "Hand Over First…" choice of a tab's switch to Standard.
    func showHandover(from tab: ChatTab? = nil) {
        guard EUProfile.isolated, chatTabs.contains(where: { $0.mode == .eu }) else { return }
        if let tab, tab.mode == .eu { handoverTab = tab }
        if let handoverWindow {
            Front.show(handoverWindow.window)
            Front.activate()
            return
        }
        let model = HandoverModel()
        model.chatProvider = { [weak self] in
            (self?.chatTabs ?? []).filter { $0.mode == .eu && $0.session.chatURL != nil }
                .map { HandoverModel.ChatChoice(id: $0.session.id, name: $0.tabName.title) }
        }
        model.askChat = { [weak self] id, completion in
            guard let tab = self?.chatTabs.first(where: { $0.session.id == id }) else { completion(false); return }
            tab.askForHandoverSummary(completion: completion)
        }
        model.onSwitchToStandard = { [weak self] in
            guard let self else { return }
            self.handoverWindow?.window?.close()
            let tab = self.handoverTab.flatMap { $0.mode == .eu ? $0 : nil }
                ?? self.keyChatTab.flatMap { $0.mode == .eu ? $0 : nil } ?? self.chatTabs.last { $0.mode == .eu }
            guard let tab else { return }
            self.switchTab(tab, to: .standard, afterRelease: true)
        }
        let controller = HandoverWindowController(model: model)
        controller.onClosed = { [weak self] in self?.handoverWindow = nil }
        handoverWindow = controller
        Front.show(controller.window)
        Front.activate()
        Trace.log("handover: window opened")
    }
}
