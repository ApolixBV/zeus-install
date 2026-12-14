import AppKit
import Foundation
import SwiftUI

/// The local, opt-in review of the files in the old EU vault (zeus references/zeus-editor.md, "legacy-vault approval"). Zeus lists a
/// project's vault files only as opaque identifiers, checks one file (`handoff legacy <project> --review <id>`) and, with the app's
/// signed approval of exactly those bytes, copies it into `clients/<project>/handoff/legacy-cleared/<id>/` with a receipt
/// (`--stage`). Nothing is written to the vault, its index or its stubs, and an original is never moved or deleted.
///
/// The vault is open only for the review: it opens after Touch ID, and it locks again when the review window closes. While it is open,
/// no chat and no automation starts (`archiveMounted`), so no session can read it, and a review does not start while one runs. Zeus reads the
/// vault at `~/.zeus/eu`; simple EU keeps its Editor state in that folder too, and a mount would hide it, so the folder is set aside
/// (renamed, never copied or deleted) for the review and put back after the lock (`EUFolderHold`).
final class LegacyReview: ObservableObject {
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
        case busy
        /// Zeus checked the file; the digest is of the bytes that an approval covers.
        case clear(String)
        case held(String)
        case staged(String)
        case failed(String)
    }

    struct File: Identifiable, Equatable {
        let project: String
        let id: String
        var state = State.unchecked
        var key: String { project + "/" + id }
    }

    @Published private(set) var phase = Phase.closed
    @Published private(set) var files: [File] = []
    @Published private(set) var message: String?
    private let queue = DispatchQueue(label: "zeus.legacy-review")
    /// The window closed while the vault was still opening: the review ends as soon as it is open.
    private var closeWhenOpen = false

    // MARK: Start and end

    /// The words why a review can not start now, or nil. Main queue.
    static func refusal() -> String? {
        guard FileSharing.shared.status == .active else { return "Shared files are not on yet." }
        if SessionManager.shared.sessions.contains(where: \.isAlive) || AutomationCenter.shared.isRunning {
            return "Close every Zeus tab first: the old vault opens for the review, and no chat may run while it is open."
        }
        guard EUVault.shared.exists else { return "There is no old EU vault on this Mac." }
        if EUVault.shared.isMounted || isOpen { return "The EU vault is already open." }
        guard FileManager.default.fileExists(atPath: Paths.workspace + "/scripts/zeus.py") else { return "The Zeus workspace is not in ~/Code/zeus." }
        return nil
    }

    /// Sets the simple EU folder aside, opens the vault after Touch ID, and lists the held files. Main queue.
    func begin() {
        guard phase == .closed else { return }
        if let refusal = Self.refusal() { message = refusal; Trace.log("legacy review: refused: \(refusal)"); return }
        // The tick lock excludes every automation run, also one of the LaunchAgent in another process, until the review has ended.
        guard let tickLock = AutomationCenter.holdTickLock() else {
            message = "An automation run is in progress. Try again when it has finished: no run may start while the old vault is open."
            Trace.log("legacy review: refused: an automation tick holds the lock")
            return
        }
        Self.tickLock = tickLock
        Self.setOpen(true)
        phase = .opening
        message = nil
        files = []
        closeWhenOpen = false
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

    /// Locks the vault and puts the folder back. Main queue. The review stays closed to sessions while the vault is still open.
    func close() {
        if phase == .opening { closeWhenOpen = true }
        if phase == .open { end(nil) }
    }

    private func end(_ note: String?) {
        phase = .closing
        message = note
        EUVault.shared.lock(force: true) { result in
            if case let .failure(failure) = result {
                self.message = "The EU vault could not be locked (\(failure.localizedDescription)). Quit Zeus to lock it; no chat starts until then."
                Trace.log("legacy review: vault stays open")
                return
            }
            self.queue.async {
                let restored = EUFolderHold.restore()
                DispatchQueue.main.async {
                    if !restored { self.message = "The folder that holds your simple EU files is still set aside. The next start of Zeus puts it back." }
                    Self.setOpen(false)
                    self.files = []
                    self.phase = .closed
                    Trace.log("legacy review: closed, folder \(restored ? "back" : "still set aside")")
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
            if self.closeWhenOpen { self.end(nil) }
        }
    }

    /// Asks Zeus to check one file. Main queue.
    func review(_ project: String, _ id: String) {
        guard phase == .open, let at = files.firstIndex(where: { $0.key == project + "/" + id }), files[at].state != .busy else { return }
        files[at].state = .busy
        queue.async {
            var next: State
            do {
                let answer = try self.cli().run(["handoff", "legacy", project, "--review", id]).json
                if answer["project"] as? String == project, answer["id"] as? String == id, answer["status"] as? String == "clear",
                   let digest = answer["sha256"] as? String, digest.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil {
                    next = .clear(digest)
                } else {
                    next = .held(answer["reason"] as? String ?? "held")
                }
            } catch { next = .failed(error.localizedDescription) }
            Trace.log("legacy review: review \(project) \(id): \(Self.trace(next))")
            DispatchQueue.main.async { self.set(project, id, next) }
        }
    }

    /// The user approves the file that Zeus checked: the app signs the approval of exactly those bytes, then asks Zeus to copy it.
    /// A refusal removes the approval again. Main queue.
    func approve(_ project: String, _ id: String) {
        guard phase == .open, let at = files.firstIndex(where: { $0.key == project + "/" + id }), case let .clear(digest) = files[at].state else { return }
        files[at].state = .busy
        queue.async {
            var next: State
            var approved = false
            do {
                try FileSharing.shared.records.writeApproval(project: project, id: id, sha256: digest, signer: try FileSharing.shared.signer())
                approved = true
                let answer = try self.cli().run(["handoff", "legacy", project, "--stage", id]).json
                if answer["project"] as? String == project, answer["id"] as? String == id, answer["status"] as? String == "staged", answer["sha256"] as? String == digest,
                   let path = answer["path"] as? String {
                    next = .staged(path)
                } else {
                    next = .held(answer["reason"] as? String ?? "held")
                }
            } catch { next = .failed(error.localizedDescription) }
            if approved, !Self.isStaged(next) { FileSharing.shared.records.removeApproval(project: project, id: id) }
            Trace.log("legacy review: approve \(project) \(id): \(Self.trace(next))")
            DispatchQueue.main.async { self.set(project, id, next) }
        }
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
        case .busy: return "busy"
        case .clear: return "clear"
        case let .held(reason): return "held \(reason)"
        case let .staged(path): return "staged \(path)"
        case let .failed(words): return "failed \(words)"
        }
    }

    /// Zeus gives a reason code; these are its words.
    static func words(_ reason: String) -> String {
        switch reason {
        case "no-compatible-activation": return "Zeus and Zeus Editor are not both on the shared file version after a restart."
        case "no-approval", "approval-mismatch": return "Zeus has no approval for exactly these bytes."
        case "destination-exists": return "Already copied to the shared files."
        case "destination-conflict": return "The shared folder holds a different file; nothing was changed."
        case "publication-in-progress": return "Another copy of this file is in progress."
        default: return reason.replacingOccurrences(of: "-", with: " ")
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
        guard rename(mount, held) == 0 else { throw Failure(message: "The app could not set \(EUSetup.display(mount)) aside for the review.") }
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

// MARK: Window

final class LegacyReviewWindowController: NSWindowController, NSWindowDelegate {
    var onClosed: (() -> Void)?

    init(model: LegacyReview) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 560),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Review Legacy EU Files"
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: LegacyReviewView(model: model))
        window.setContentSize(NSSize(width: 760, height: 560))
        window.center()
        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ notification: Notification) {
        LegacyReview.shared.close()
        onClosed?()
    }
}

struct LegacyReviewView: View {
    @ObservedObject var model: LegacyReview

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Review files from the old EU vault").font(.custom("PPObjectSans-Semibold", size: 16))
            Text("Zeus checks each file again. A file that passes can be copied into the shared project files, so Standard and EU tabs both read it. "
                + "The vault is not changed and no original is deleted. Zeus shows only the file's code, not its name or content. "
                + "The vault opens only while this window is open.")
                .fixedSize(horizontal: false, vertical: true)
            if let message = model.message { Text(message).foregroundStyle(Brand.accent).fixedSize(horizontal: false, vertical: true) }
            switch model.phase {
            case .closed, .opening: Text("Opening the vault…")
            case .closing: Text("Locking the vault…")
            case .open: list
            }
            Spacer(minLength: 0)
        }
        .padding(24)
        .font(.custom("ObjectSans-Regular", size: 13))
        .background(Brand.background)
        .foregroundStyle(Brand.foreground)
        .tint(Brand.accent)
        .preferredColorScheme(.dark)
        .frame(minWidth: 680, minHeight: 420)
    }

    private var list: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(model.files) { file in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(file.project) · file \(file.id.dropFirst("vault:".count))")
                            Text(status(file.state)).font(.system(size: 11)).foregroundStyle(Brand.foreground.opacity(0.7))
                        }
                        Spacer()
                        actions(file)
                    }
                    Divider()
                }
            }
        }
    }

    @ViewBuilder private func actions(_ file: LegacyReview.File) -> some View {
        switch file.state {
        case .unchecked, .held, .failed: Button("Check") { model.review(file.project, file.id) }
        case .clear: Button("Approve and Copy") { model.approve(file.project, file.id) }
        case .busy, .staged: EmptyView()
        }
    }

    private func status(_ state: LegacyReview.State) -> String {
        switch state {
        case .unchecked: return "Not checked yet"
        case .busy: return "Working…"
        case let .clear(digest): return "Clear. Fingerprint \(digest.prefix(12))… An approval covers exactly these bytes."
        case let .held(reason): return "Held: \(LegacyReview.words(reason))"
        case let .staged(path): return "Copied to \(path)"
        case let .failed(words): return "Failed: \(words)"
        }
    }
}
