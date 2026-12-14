import Foundation

/// Shared cleared files: EU and Standard tabs read the same saved files of a project (zeus references/eu-mode.md, zeus-editor
/// docs/chat.md "Save to project"), and the live EU vault and the handover are retired.
///
/// The transition has four steps, and the app takes each one only when the versions that run allow it:
/// 1. The installed Zeus (`version`: contract 7 or later, with its file policy) and Zeus Editor (the contract that it reported, and
///    its attachment key list) must both be the compatible ones. An old or mixed pair keeps today's boundary: nothing here changes.
/// 2. A Mac that runs isolated EU (`isolation` in the EU profile) turns isolation off by itself at the first start, before a tab opens,
///    unless the person went back (`retireIsolation`; Shared Files asks the same question after a Go Back). Isolation off stops the
///    vault and the handover for new chats; the encrypted vault stays on disk, and `rollback` turns isolation on again.
/// 3. A policy applies to a session that starts after it, so the app records the compatible versions on one app run and writes its signed
///    activation record on a later run (`Transition`). No tab changes its policy while it runs.
/// 4. With the activation record, the next start copies every file of the old vault that Zeus clears into the project (`LegacyReview`).
///
/// The app never deletes anything and never writes the vault, its index or its stubs. It opens the vault (Touch ID) only for the copy,
/// and only Zeus copies a file, after its own check.
final class FileSharing {
    static let shared = FileSharing()
    static let changed = Notification.Name("ZeusFileSharingChanged")

    enum Status: Equatable {
        case unchecked
        /// Not on; the reason is a sentence for the user.
        case off(String)
        case needsIsolationChoice
        case waitingForRestart
        case active
    }

    struct Failure: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private(set) var status = Status.unchecked
    /// What the activation recorded, for the review and the dialogs.
    private(set) var versions: ZeusVersions?
    let records = SharedFileRecords(folder: Paths.home + "/.zeus")
    private let keys: VaultKeyStore = KeychainVaultKeyStore.standard(service: "io.github.theo-henry.zeus.shared-files", account: "app-signing")
    private let queue = DispatchQueue(label: "zeus.file-sharing")

    static var stateFile: String { Paths.appSupport + "/file-sharing.json" }

    // MARK: At the app start

    /// The first tab waits for the start step (the check and the switch of isolation) and no longer; the copy of the old vault's cleared
    /// files runs on, and a tab asked for meanwhile waits for it in `LegacyReview.deferChat`. A step that does not end opens the tab after 30 seconds.
    private(set) var startStepDone = false
    private var waitingForStartStep: [() -> Void] = []

    func afterStartStep(_ body: @escaping () -> Void) {
        if startStepDone { body(); return }
        waitingForStartStep.append(body)
        if waitingForStartStep.count == 1 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.startStepEnded() }
        }
    }

    func startStepEnded() {
        startStepDone = true
        let waiting = waitingForStartStep
        waitingForStartStep = []
        waiting.forEach { $0() }
    }

    /// At the start, right after the vault is locked and before any session: puts back a folder that a review set aside, then checks
    /// the versions and takes the step that they allow.
    func appStarted() {
        LegacyReview.recoverAtStart()
        queue.async { self.evaluate("start") }
    }

    /// Checks again (an update of Zeus or Zeus Editor can change the answer; the next start applies it). `done` runs on the main queue.
    func refresh(done: (() -> Void)? = nil) { queue.async { self.evaluate("refresh", done: done) } }

    private func evaluate(_ why: String, done: (() -> Void)? = nil) {
        var state = loadState()
        let before = state
        let compatibility = Self.compatibility()
        let step = Transition.step(&state, compatibility: compatibility, isolation: EUProfile.isolated, run: ShellEnvironment.runID)
        var result: Status
        var active: ZeusVersions?
        switch step {
        case let .off(reason): result = .off(reason)
        case .needsIsolationChoice:
            // Isolation is on again (the person followed a refused Go Back, or restored it): nothing is left to undo.
            if state.retirement != nil { state.keepIsolation = true }
            state.retirement = nil
            result = .needsIsolationChoice
        case .waitingForRestart: result = .waitingForRestart
        case let .activate(found):
            do {
                if !records.activationIsCurrent(found) { try records.writeActivation(found, signer: try signer()) }
                result = .active
                active = found
            } catch {
                result = .off("The app could not record the shared file policy: \(error.localizedDescription)")
            }
        }
        // Zeus holds every legacy stage while the record is missing or names other versions.
        if result != .active {
            do { try records.removeActivation() } catch { result = .off("The app could not remove the old sharing record: \(error.localizedDescription)") }
        }
        let keepIsolation = state.keepIsolation == true
        // A Mac that never meets a compatible pair keeps no file here: an update must leave the user data as it was.
        if state != before { saveState(state) }
        Trace.log("file sharing: \(why): \(Self.trace(result))")
        DispatchQueue.main.async {
            self.status = result
            self.versions = active
            NotificationCenter.default.post(name: Self.changed, object: nil)
            if why == "start" {
                // The choice is made once, without a question: isolation goes off at a start before the first tab, unless the person went back.
                if result == .needsIsolationChoice, !keepIsolation {
                    self.retireIsolation { _ in self.startStepEnded() }
                } else {
                    // The copy runs on while the first tab opens: that tab waits for it (`LegacyReview.deferChat`).
                    if result == .active { LegacyReview.shared.copyAtStart() }
                    self.startStepEnded()
                }
            }
            done?()
        }
    }

    static func trace(_ status: Status) -> String {
        switch status {
        case .unchecked: return "unchecked"
        case let .off(reason): return "off (\(reason))"
        case .needsIsolationChoice: return "isolation on: asks the user"
        case .waitingForRestart: return "waiting for a restart"
        case .active: return "active"
        }
    }

    // MARK: Versions

    /// Whether the installed Zeus and Zeus Editor are the compatible pair. Off the main queue.
    static func compatibility() -> Compatibility {
        let zeus = (try? HandoffCLI(profile: EUProfile.load()).run(["version"], appendJSON: false))?.json
        let recorded = Handover.read(".zeus/editor-contract.json", under: Paths.workspace)
            .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        return Compatibility.evaluate(zeusVersion: zeus, editorContract: recorded?["contract"] as? Int ?? 0,
                                      editorKnowsKeyList: editorKnowsKeyList())
    }

    private static var keyListCheck: (root: String, changed: Date?, result: Bool)?

    /// The newest installed Zeus Editor keeps its attachment keys in a list that Zeus accepts (`attachment_keys`), so its admitted
    /// files stay readable after a restart. Only that Zeus Editor has the word in its `dist`. The answer is kept until the folder changes.
    static func editorKnowsKeyList(root: String? = EUProfile.newestEditorRoot()) -> Bool {
        guard let root else { return false }
        let dist = root + "/dist"
        let changed = (try? FileManager.default.attributesOfItem(atPath: dist))?[.modificationDate] as? Date
        if let cached = keyListCheck, cached.root == root, cached.changed == changed { return cached.result }
        let marker = Data("attachment_keys".utf8)
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: dist)) ?? []).filter { $0.hasSuffix(".mjs") }
        let result = files.contains { name in FileManager.default.contents(atPath: dist + "/" + name).map { $0.range(of: marker) != nil } ?? false }
        keyListCheck = (root, changed, result)
        return result
    }

    // MARK: Signing

    /// The app's signing key: made on first use and kept in the keychain item that only the app reads without a question.
    func signer() throws -> AppSigner {
        do {
            if let seed = try keys.read() { return try AppSigner(seed: seed) }
            let seed = AppSigner.newSeed()
            try keys.save(seed)
            return try AppSigner(seed: seed)
        } catch let failure as EUVault.Failure {
            throw Failure(message: failure.localizedDescription)
        }
    }

    // MARK: The user's choices (main queue)

    /// The words why no change of the policy can start now, or nil.
    static func changeRefusal() -> String? {
        if SessionManager.shared.sessions.contains(where: \.isAlive) || AutomationCenter.shared.isRunning {
            return "Close every Zeus tab first. A chat keeps the file policy that it started with."
        }
        if LegacyReview.isOpen { return "Wait until the copy of the legacy files has ended." }
        if EUVault.shared.isMounted { return "The EU vault is open. Quit Zeus to lock it, then try again." }
        return nil
    }

    /// Turns isolated EU off after the user's yes: the profile changes in one atomic write, its old text is kept for `rollback`, and
    /// the activation waits for the next app run. The vault is not touched. Completion on the main queue: nil, or the reason.
    func retireIsolation(completion: @escaping (String?) -> Void) {
        if let refusal = Self.changeRefusal() { Trace.log("file sharing: isolation off: \(refusal)"); completion(refusal); return }
        guard status == .needsIsolationChoice else { completion("The shared file policy is not available now."); return }
        queue.async {
            let reason = self.retireNow()
            Trace.log("file sharing: isolation off: \(reason ?? "done")")
            self.evaluate("isolation off")
            DispatchQueue.main.async { completion(reason) }
        }
    }

    private func retireNow() -> String? {
        let profile = EUProfile.load()
        guard let file = profile.file, profile.isolation, case let .compatible(found) = Self.compatibility() else {
            return "Zeus and Zeus Editor are not both ready for shared files."
        }
        guard let data = FileManager.default.contents(atPath: file), let original = String(data: data, encoding: .utf8) else {
            return "The EU profile can not be read."
        }
        let written: String
        do { written = try ProfileSwitch.isolationOff(profileText: original) } catch { return error.localizedDescription }
        var state = loadState()
        state.retirement = TransitionState.Retirement(profile: file, original: original, written: written)
        Transition.markChanged(&state, versions: found, run: ShellEnvironment.runID)
        // The record comes first: a crash after the write still shows what to undo, so no record means no write.
        guard saveState(state) else { return "The app could not save how to undo the change, so it changed nothing." }
        if let failure = Self.replace(file, with: written) {
            state.retirement = nil
            state.seenRun = nil
            saveState(state)
            return failure
        }
        return nil
    }

    /// Turns isolated EU on again, as before the change: only while the profile still has the text that the app wrote (or the old
    /// text). The vault was never changed, so it opens with Touch ID as before. The activation record goes first, so that Zeus holds
    /// every legacy stage at once. Completion on the main queue: nil, or the reason.
    func rollback(completion: @escaping (String?) -> Void) {
        if let refusal = Self.changeRefusal() { Trace.log("file sharing: rollback: \(refusal)"); completion(refusal); return }
        queue.async {
            let reason = self.rollbackNow()
            Trace.log("file sharing: rollback: \(reason ?? "done")")
            self.evaluate("rollback")
            DispatchQueue.main.async { completion(reason) }
        }
    }

    private func rollbackNow() -> String? {
        var state = loadState()
        guard let retirement = state.retirement else { return "Isolated EU was not turned off by the app." }
        if EUProfile.isolated {
            do { try records.removeActivation() } catch { return error.localizedDescription }
            state.retirement = nil
            state.seenRun = nil
            state.seenContract = nil
            state.seenPolicy = nil
            saveState(state)
            return nil
        }
        // Zeus Editor reads the newest installed version's profile: after an update the saved file is not the one that counts.
        guard EUProfile.load().file == retirement.profile else {
            return "Zeus Editor now reads another EU profile than the one the app changed. Set \"isolation\" to true in the profile of the newest Zeus Editor by hand."
        }
        do { try records.removeActivation() } catch { return error.localizedDescription }
        let current = FileManager.default.contents(atPath: retirement.profile).flatMap { String(data: $0, encoding: .utf8) }
        if current == retirement.written {
            if let failure = Self.replace(retirement.profile, with: retirement.original) { return failure }
        } else if current != retirement.original {
            return "The EU profile changed after the app turned isolation off, so the app leaves it as it is. Set \"isolation\" to true in it by hand."
        }
        guard EUProfile.isolated else { return "Isolation is still off in the EU profile that Zeus Editor reads. Set \"isolation\" to true in it by hand." }
        state.retirement = nil
        state.keepIsolation = true
        state.seenRun = nil
        state.seenContract = nil
        state.seenPolicy = nil
        saveState(state)
        return nil
    }

    /// Writes `text` over `path` with one rename, keeping the file's permissions. The failure words, or nil.
    private static func replace(_ path: String, with text: String) -> String? {
        let temporary = path + ".zeus-app-\(getpid())"
        let manager = FileManager.default
        let mode = (try? manager.attributesOfItem(atPath: path))?[.posixPermissions] as? Int ?? 0o644
        do {
            try Data(text.utf8).write(to: URL(fileURLWithPath: temporary), options: [.withoutOverwriting])
            chmod(temporary, mode_t(mode))
        } catch { return "The app could not write next to the EU profile (\(error.localizedDescription))." }
        guard rename(temporary, path) == 0 else {
            unlink(temporary)
            return "The app could not replace the EU profile."
        }
        return nil
    }

    var canRollback: Bool { loadState().retirement != nil }

    var legacyCopyTried: Bool { loadState().legacyCopyTried == true }

    /// Serialized with `evaluate`, which writes the whole state.
    func markLegacyCopyTried() {
        queue.async {
            var state = self.loadState()
            state.legacyCopyTried = true
            self.saveState(state)
        }
    }

    // MARK: State

    private func loadState() -> TransitionState {
        FileManager.default.contents(atPath: Self.stateFile).flatMap { try? JSONDecoder().decode(TransitionState.self, from: $0) } ?? TransitionState()
    }

    @discardableResult
    private func saveState(_ state: TransitionState) -> Bool {
        guard let data = try? JSONEncoder().encode(state) else { return false }
        do { try data.write(to: URL(fileURLWithPath: Self.stateFile), options: .atomic) } catch {
            Trace.log("file sharing: state not saved: \(error.localizedDescription)")
            return false
        }
        return true
    }
}
