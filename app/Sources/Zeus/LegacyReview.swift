import AppKit
import Foundation

/// The copy of the cleared files of the old EU vault (zeus references/zeus-editor.md, "legacy-vault approval"). Zeus lists a
/// project's vault files only as opaque identifiers, checks one file (`handoff legacy <project> --review <id>`) and, with the app's
/// signed record of exactly those bytes, copies it into `clients/<project>/handoff/legacy-cleared/<id>/` with a receipt
/// (`--stage`). Nothing is written to the vault, its index or its stubs, and an original is never moved or deleted.
///
/// The person decides nothing per file: Zeus's own check is the gate, and a file that Zeus holds is never copied. The vault is open
/// only for the copy: it opens after Touch ID, and it locks again when the copy has ended. While it is open,
/// no chat and no automation starts (`archiveMounted`), so no session can read it, and a copy does not start while one runs. Zeus reads the
/// vault at `~/.zeus/eu`; simple EU keeps its Editor state in that folder too, and a mount would hide it, so the folder is set aside
/// (renamed, never copied or deleted) for the copy and put back after the lock (`EUFolderHold`).
final class LegacyReview {
    static let shared = LegacyReview()

    private static let lock = NSLock()
    private static var open = false

    /// From the start of a review until the vault is locked and the folder is back. Readable from any thread.
    static var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return open
    }

    /// The old vault is mounted at `~/.zeus/eu` while the profile has no isolation: by a review, or left by a crash or a failed lock (the
    /// flag above lives only in memory). No chat and no automation run, in the app or the LaunchAgent tick, starts then: a Standard
    /// session would have no read block, and a simple EU session would write its state into the archive.
    static var archiveMounted: Bool { isOpen || (!EUProfile.isolated && EUVault.isOpen) }

    /// Held from the start of a review until the vault is locked and the folder is back.
    private static var tickLock: Int32 = -1

    private static func setOpen(_ value: Bool) {
        lock.lock()
        open = value
        if !value {
            AutomationCenter.releaseTickLock(tickLock)
            tickLock = -1
        }
        lock.unlock()
    }

    enum Phase: Equatable { case closed, opening, open, closing }

    enum State: Equatable {
        case unchecked
        /// Zeus checked the file; the digest is of the bytes that an approval covers.
        case clear(String)
        case held(String)
        case staged(String)
        /// Zeus found the cleared copy already in the shared files (an earlier copy): its signed record stays.
        case present
        case failed(String)
    }

    struct File: Identifiable, Equatable {
        let project: String
        let id: String
        var state = State.unchecked
        var key: String { project + "/" + id }
    }

    private(set) var phase = Phase.closed
    private(set) var files: [File] = []
    private(set) var message: String?
    private let queue = DispatchQueue(label: "zeus.legacy-review")
    /// Called on the main queue with the outcome and its words: once the vault is locked again, or at once when the copy can not start.
    private var finished: ((Outcome, String) -> Void)?
    private var outcome = Outcome.failed
    /// Chats that were asked for while the copy ran: they start when the vault is locked again.
    private var waitingChats: [() -> Void] = []
    /// True after a copy whose vault could not be locked: nothing waits for it any more, and a chat gets the words to quit Zeus.
    private(set) var vaultLeftOpen = false
    /// A copy is running and will end: its vault is open only until then.
    var copyRuns: Bool { phase != .closed && !vaultLeftOpen }

    enum Outcome { case refused, failed, copied }

    // MARK: Start and end

    /// The words why a review can not start now, or nil. Main queue.
    static func refusal() -> String? {
        guard FileSharing.shared.status == .active else { return "Shared files are not on yet." }
        if SessionManager.shared.sessions.contains(where: \.isAlive) || AutomationCenter.shared.isRunning {
            return "Close every Zeus tab first: the old vault opens for the copy, and no chat may run while it is open."
        }
        guard EUVault.shared.exists else { return "There is no old EU vault on this Mac." }
        if EUVault.shared.isMounted || isOpen { return "The EU vault is already open." }
        guard FileManager.default.fileExists(atPath: Paths.workspace + "/scripts/zeus.py") else { return "The Zeus workspace is not in ~/Code/zeus." }
        return nil
    }

    /// Sets the simple EU folder aside, opens the vault after Touch ID, and copies the files that Zeus clears. `finished` gets the
    /// words of the result on the main queue, also when the copy does not start. Main queue.
    func begin(finished: ((Outcome, String) -> Void)? = nil) {
        guard phase == .closed else { return }
        if let refusal = Self.refusal() { message = refusal; Trace.log("legacy review: refused: \(refusal)"); finished?(.refused, refusal); return }
        // The tick lock excludes every automation run, also one of the LaunchAgent in another process, until the review has ended.
        guard let tickLock = AutomationCenter.holdTickLock() else {
            message = "An automation run is in progress. Try again when it has finished: no run may start while the old vault is open."
            Trace.log("legacy review: refused: an automation tick holds the lock")
            finished?(.refused, message ?? "")
            return
        }
        Self.tickLock = tickLock
        Self.setOpen(true)
        phase = .opening
        message = nil
        files = []
        self.finished = finished
        outcome = .failed
        queue.async {
            do { try EUFolderHold.setAside() } catch {
                DispatchQueue.main.async { self.end(error.localizedDescription) }
                return
            }
            DispatchQueue.main.async {
                EUVault.shared.unlock { result in
                    switch result {
                    case .success: self.queue.async { self.list() }
                    case let .failure(failure): self.end(failure.localizedDescription)
                    }
                }
            }
        }
    }

    /// Once after the switch, at a start (a tab asked for meanwhile waits, `deferChat`): copies the cleared files of the old vault without a question (a
    /// Touch ID prompt opens the vault). A start that finds a tab or a run waits for the next start; a copy that began counts as tried,
    /// and Shared Files can copy again. Main queue.
    func copyAtStart() {
        let sharing = FileSharing.shared
        guard phase == .closed, sharing.status == .active, EUVault.shared.exists, !sharing.legacyCopyTried, Self.refusal() == nil else { return }
        Trace.log("legacy review: copy at start")
        begin()
        if phase != .closed { sharing.markLegacyCopyTried() }
    }

    /// A chat that is asked for while the copy runs waits for the end of the copy, with a one-line note on screen, and starts by itself.
    /// False when no copy runs: the caller starts the chat now. Main queue.
    func deferChat(_ start: @escaping () -> Void) -> Bool {
        guard phase != .closed, !vaultLeftOpen else { return false }
        waitingChats.append(start)
        CopyWaitNote.show()
        Trace.log("legacy review: a chat waits for the copy")
        return true
    }

    private func startWaitingChats() {
        let waiting = waitingChats
        waitingChats = []
        CopyWaitNote.close()
        waiting.forEach { $0() }
    }

    /// Locks the vault and puts the folder back, then tells `finished` the result. The old vault counts as open until then: no chat starts.
    private func end(_ note: String?) {
        phase = .closing
        message = note
        EUVault.shared.lock(force: true) { result in
            if case let .failure(failure) = result {
                self.message = [note, "The EU vault could not be locked (\(failure.localizedDescription)). Quit Zeus to lock it; no chat starts until then."]
                    .compactMap { $0 }.joined(separator: "\n")
                Trace.log("legacy review: vault stays open")
                self.vaultLeftOpen = true
                let done = self.finished
                self.finished = nil
                done?(.failed, self.message ?? "")
                self.startWaitingChats()
                return
            }
            self.queue.async {
                let restored = EUFolderHold.restore()
                DispatchQueue.main.async {
                    if !restored {
                        self.message = [note, "The folder that holds your simple EU files is still set aside. The next start of Zeus puts it back."]
                            .compactMap { $0 }.joined(separator: "\n")
                    }
                    Self.setOpen(false)
                    self.files = []
                    self.phase = .closed
                    Trace.log("legacy review: closed, folder \(restored ? "back" : "still set aside")")
                    let done = self.finished
                    self.finished = nil
                    done?(restored ? self.outcome : .failed, self.message ?? "")
                    self.startWaitingChats()
                }
            }
        }
    }

    /// At the app start, after the vault is locked: a folder that a review set aside before a crash or a quit goes back.
    static func recoverAtStart() {
        if EUFolderHold.exists { Trace.log("legacy review: folder set aside by an earlier review: \(EUFolderHold.restore() ? "put back" : "kept")") }
    }

    // MARK: The files

    private func cli() -> HandoffCLI { HandoffCLI(profile: EUProfile.load()) }

    /// Every project of the workspace that has an index in the open vault, with its held files. Queue.
    private func list() {
        var found: [File] = []
        var notes: [String] = []
        let clients = Paths.workspace + "/clients"
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: clients)) ?? []).sorted()
        for project in names where project.range(of: #"^[a-z0-9][a-z0-9-]{0,63}$"#, options: .regularExpression) != nil
            && Handover.isRegularFile(EUVault.mountPoint + "/vault/\(project)/index.json") {
            do {
                let answer = try cli().run(["handoff", "legacy", project]).json
                guard answer["project"] as? String == project, let held = answer["held"] as? [String] else { throw HandoffCLI.Failure(message: "Zeus answered for another project.") }
                found += held.filter { $0.range(of: #"^vault:[0-9a-f]{8}$"#, options: .regularExpression) != nil }.sorted().map { File(project: project, id: $0) }
                let unknown = answer["unknown"] as? Int ?? 0
                if unknown > 0 { notes.append("\(project): \(unknown) index entries stay held (not a file that Zeus can name).") }
            } catch {
                notes.append("\(project): \(error.localizedDescription)")
            }
        }
        // A vault project without a folder in this workspace (renamed or deleted) cannot be reviewed here: say so, by count only.
        let archived = ((try? FileManager.default.contentsOfDirectory(atPath: EUVault.mountPoint + "/vault")) ?? [])
            .filter { !names.contains($0) && !$0.hasPrefix(".") }
        if !archived.isEmpty {
            notes.append("\(archived.count) project\(archived.count == 1 ? "" : "s") in the old vault \(archived.count == 1 ? "has" : "have") no folder in this workspace: \(archived.count == 1 ? "its" : "their") files stay held.")
        }
        Trace.log("legacy review: listed \(found.count) files in \(Set(found.map(\.project)).count) projects")
        DispatchQueue.main.async {
            self.files = found
            self.message = notes.isEmpty ? (found.isEmpty ? "No held files in the old vault." : nil) : notes.joined(separator: "\n")
            self.phase = .open
            self.queue.async { self.copyAll(found) }
        }
    }

    /// Checks every listed file with Zeus and copies each one that Zeus clears, then locks the vault. Queue.
    private func copyAll(_ listed: [File]) {
        var copied = 0
        var present = 0
        var kept = 0
        for file in listed {
            var state = checkNow(file.project, file.id)
            if case let .clear(digest) = state { state = stageNow(file.project, file.id, digest) }
            if Self.isStaged(state) { copied += 1 } else if state == .present { present += 1 } else { kept += 1 }
            DispatchQueue.main.async { self.set(file.project, file.id, state) }
        }
        Trace.log("legacy review: copied \(copied) files, \(present) were already there, \(kept) stay held")
        DispatchQueue.main.async {
            let summary = "\(copied) cleared file\(copied == 1 ? "" : "s") copied into the shared project files, \(present) already there, \(kept) held back by Zeus."
            self.outcome = .copied
            self.end([listed.isEmpty ? nil : summary, self.message].compactMap { $0 }.joined(separator: "\n"))
        }
    }

    /// Asks Zeus to check one file. Queue.
    private func checkNow(_ project: String, _ id: String) -> State {
        var next: State
        do {
            let answer = try cli().run(["handoff", "legacy", project, "--review", id]).json
            if answer["project"] as? String == project, answer["id"] as? String == id, answer["status"] as? String == "clear",
               let digest = answer["sha256"] as? String, digest.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil {
                next = .clear(digest)
            } else {
                next = .held(answer["reason"] as? String ?? "held")
            }
        } catch { next = .failed(error.localizedDescription) }
        Trace.log("legacy review: review \(project) \(id): \(Self.trace(next))")
        return next
    }

    /// The app signs the record of exactly the bytes that Zeus cleared, then asks Zeus to copy them. A refusal removes the record
    /// again. Queue.
    private func stageNow(_ project: String, _ id: String, _ digest: String) -> State {
        var next: State
        var approved = false
        do {
            try FileSharing.shared.records.writeApproval(project: project, id: id, sha256: digest, signer: try FileSharing.shared.signer())
            approved = true
            let answer = try cli().run(["handoff", "legacy", project, "--stage", id]).json
            if answer["project"] as? String == project, answer["id"] as? String == id, answer["status"] as? String == "staged", answer["sha256"] as? String == digest,
               let path = answer["path"] as? String {
                next = .staged(path)
            } else if answer["reason"] as? String == "destination-exists" {
                next = .present
            } else {
                next = .held(answer["reason"] as? String ?? "held")
            }
        } catch { next = .failed(error.localizedDescription) }
        if approved, !Self.isStaged(next), next != .present { FileSharing.shared.records.removeApproval(project: project, id: id) }
        Trace.log("legacy review: approve \(project) \(id): \(Self.trace(next))")
        return next
    }

    private func set(_ project: String, _ id: String, _ state: State) {
        if let at = files.firstIndex(where: { $0.key == project + "/" + id }) { files[at].state = state }
    }

    private static func isStaged(_ state: State) -> Bool {
        if case .staged = state { return true }
        return false
    }

    static func trace(_ state: State) -> String {
        switch state {
        case .unchecked: return "unchecked"
        case .clear: return "clear"
        case let .held(reason): return "held \(reason)"
        case let .staged(path): return "staged \(path)"
        case .present: return "present"
        case let .failed(words): return "failed \(words)"
        }
    }
}

/// The simple EU folder `~/.zeus/eu`, set aside while the old vault is mounted there. Only renames: nothing is copied or deleted.
enum EUFolderHold {
    static var held: String { Paths.home + "/.zeus/eu.set-aside-by-review" }

    struct Failure: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static var exists: Bool {
        var info = stat()
        return lstat(held, &info) == 0
    }

    /// Makes `~/.zeus/eu` free for the vault. A folder that holds files goes to `held`; an earlier set-aside folder that is still there stops the review.
    static func setAside() throws {
        let mount = EUVault.mountPoint
        if exists { throw Failure(message: "A folder from an earlier review is still set aside (\(EUSetup.display(held))). Move it back to \(EUSetup.display(mount)) by hand if it holds your files.") }
        var info = stat()
        guard lstat(mount, &info) == 0 else { return }
        guard Handover.isDirectory(mount), !EUVault.isMountPoint(mount) else { throw Failure(message: "\(EUSetup.display(mount)) is not a plain folder.") }
        if EUVault.mountFolderIsFree() { return }
        guard rename(mount, held) == 0 else { throw Failure(message: "The app could not set \(EUSetup.display(mount)) aside for the copy.") }
        Trace.log("legacy review: simple EU folder set aside")
    }

    /// Puts the folder back after the vault is locked. False when something else is in the way: it stays set aside, and the next start tries again.
    @discardableResult
    static func restore() -> Bool {
        guard exists else { return true }
        let mount = EUVault.mountPoint
        guard !EUVault.isMountPoint(mount) else { return false }
        var info = stat()
        if lstat(mount, &info) == 0 {
            // The mount folder is empty after the lock: only an empty folder is taken away to make room.
            guard EUVault.mountFolderIsFree(), rmdir(mount) == 0 else { return false }
        }
        return rename(held, mount) == 0
    }
}
