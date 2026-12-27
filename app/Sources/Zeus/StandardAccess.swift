import AppKit
import SwiftUI

/// Who may use Standard mode: the answer of the workspace Zeus, `python3 scripts/zeus.py standard-access [--check] --json`
/// (zeus references/eu-mode.md, "Standard access"), the same answer that zeus reads (zeus-editor src/chat/standard-access.js).
/// While the list `access/standard-mode.json` of the workspace is on, only a listed GitHub account may use Standard. For
/// everyone else the app opens EU tabs only and shows no way to Standard: no title-bar switch, no Switch Tab to Standard,
/// no New Standard Chat, and no Standard tab in place of an EU tab that can not start. Standard's code stays; the list
/// only decides who may use it, and the maintainer changes it in the zeus repo, with no app release.
///
/// No list file is an older Zeus, without the command and without a restriction: the app behaves as before. A list that
/// is there but gives no answer (Python missing, a broken copy) keeps Standard closed unless the list itself says
/// `"on": false`, because a restriction that can not be read must not lift itself, as Zeus's own check rules.
final class StandardAccess: ObservableObject {
    struct Answer: Equatable {
        var restricted: Bool
        var allowed: Bool
        /// The GitHub account that Zeus confirmed, when it has one: the name the maintainer puts on the list.
        var githubLogin: String?
        var reason: String?
    }

    /// How much an ask does: `status` reads the stored answer (files only); `check` also asks the GitHub CLI who is
    /// signed in when the stored answer does not allow Standard (a listed person whose confirmation is older than 24
    /// hours); `checkWhenStale` checks only when the app has not checked for an hour, so a new tab of a person who is not
    /// listed does not wait on GitHub each time.
    enum Ask { case status, check, checkWhenStale }

    static let shared = StandardAccess()
    static let changed = Notification.Name("ZeusStandardAccessChanged")
    /// The words of zeus-editor (src/chat/standard-access.js) and of the Zeus prompt hook.
    static let message = "Zeus now runs in EU mode; ask Theo Henry for Standard access."
    /// zeus-editor takes `--standard` from this build on (package.json `zeusEditorBuild`); an older one stops at it.
    static let editorBuildWithStandardFlag = 234
    private static let staleCheck: TimeInterval = 60 * 60
    // The status reads files only. The check also asks the GitHub CLI, whose own limit is 10 seconds (zeus
    // scripts/account.py), plus the start of Python. The same limits as zeus-editor.
    private static let statusTimeout: TimeInterval = 10
    private static let checkTimeout: TimeInterval = 20

    let workspace: String
    /// The last answer; nil while nothing is restricted (no list, or the list is off).
    @Published private(set) var answer: Answer?
    private var lastCheck: Date?

    init(workspace: String = Paths.workspace) {
        self.workspace = workspace
        // Until the first ask answers, a list that is on keeps Standard closed.
        answer = Self.listIsOff(workspace) ? nil
            : Answer(restricted: true, allowed: false, githubLogin: nil, reason: "Zeus has not checked who may use Standard mode yet")
    }

    /// Standard is closed to this person: the app offers only EU.
    var closed: Bool { answer.map { $0.restricted && !$0.allowed } ?? false }
    /// The list is on, so zeus without a mode flag starts EU: a Standard tab must say `--standard`.
    var restricted: Bool { answer?.restricted ?? false }

    /// The mode a new or reopened tab gets: EU while Standard is closed.
    func mode(_ wanted: ZeusMode) -> ZeusMode { closed ? .eu : wanted }

    /// Asks the workspace Zeus off the main queue, then calls `completion` on the main queue with the new answer in place.
    func refresh(_ ask: Ask, completion: (() -> Void)? = nil) {
        let stale = lastCheck.map { Date().timeIntervalSince($0) > Self.staleCheck } ?? true
        let check = ask == .check || (ask == .checkWhenStale && stale)
        let workspace = self.workspace
        DispatchQueue.global(qos: .userInitiated).async {
            let (answer, checked) = Self.read(workspace: workspace, check: check)
            DispatchQueue.main.async {
                if checked { self.lastCheck = Date() }
                Trace.log("standard access: \(Self.describe(answer))\(checked ? " (checked)" : "")")
                if answer != self.answer {
                    self.answer = answer
                    NotificationCenter.default.post(name: Self.changed, object: nil)
                }
                completion?()
            }
        }
    }

    static func describe(_ answer: Answer?) -> String {
        guard let answer else { return "open (no list, or the list is off)" }
        return "restricted=\(answer.restricted) allowed=\(answer.allowed) account=\(answer.githubLogin ?? "-")"
    }

    /// The account that the access words ask about, for Copy account name: the Google account that an EU start names in
    /// its words (EU project access), else the GitHub account that Zeus confirmed (Standard access).
    /// Words about a Google account that do not name it give none: the GitHub account is not the one they ask about.
    func accountName(in words: String?) -> String? {
        if let words, let match = words.range(of: #"Your Google account [^\s]+@[^\s]+"#, options: .regularExpression) {
            return String(words[match].dropFirst("Your Google account ".count))
        }
        return words?.contains("Google account") == true ? nil : answer?.githubLogin
    }

    func copy(_ account: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(account, forType: .string)
        Trace.log("standard access: copied account \(account)")
    }

    /// The installed Zeus Editor that the zeus command starts (the newest, as `EUProfile.newestEditorRoot` chooses) takes
    /// `--standard`. An older one stops at the flag before it can update, so a Standard tab then starts without it, as
    /// before: that zeus does not read the list, and starts Standard.
    static var editorTakesStandardFlag: Bool {
        guard let root = EUProfile.newestEditorRoot(), let data = FileManager.default.contents(atPath: root + "/package.json"),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let build = object["zeusEditorBuild"] as? Int else { return false }
        return build >= editorBuildWithStandardFlag
    }

    /// The list says `"on": false`, or there is none: no restriction, and no call of Python.
    private static func listIsOff(_ workspace: String) -> Bool {
        guard let data = FileManager.default.contents(atPath: workspace + "/access/standard-mode.json") else { return true }
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return object?["on"] as? Bool == false
    }

    /// Off the main queue: the answer, and whether it asked GitHub.
    private static func read(workspace: String, check: Bool) -> (Answer?, Bool) {
        guard !listIsOff(workspace) else { return (nil, false) }
        guard let status = run(workspace, ["standard-access", "--json"], timeout: statusTimeout) else {
            return (Answer(restricted: true, allowed: false, githubLogin: nil,
                           reason: "Zeus could not check who may use Standard mode (python3 scripts/zeus.py standard-access)"), false)
        }
        guard check, status.restricted, !status.allowed else { return (status, false) }
        return (run(workspace, ["standard-access", "--check", "--json"], timeout: checkTimeout) ?? status, true)
    }

    /// `python3 -E -s <workspace>/scripts/zeus.py --workspace <workspace> <arguments>`, as the app runs the other Zeus
    /// commands (`HandoffCLI`), with a time limit. Nil for no answer: a failed start, a time out, an exit code that is not
    /// 0, or output that is not the answer.
    private static func run(_ workspace: String, _ arguments: [String], timeout: TimeInterval) -> Answer? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-E", "-s", workspace + "/scripts/zeus.py", "--workspace", workspace] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: workspace)
        var env = ShellEnvironment.make()
        for key in env.keys where key.hasPrefix("CLAUDE_") || key.hasPrefix("ANTHROPIC_") || key == "ZEUS_MODE" { env.removeValue(forKey: key) }
        process.environment = env
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        do { try process.run() } catch { return nil }
        var data = Data()
        let read = DispatchGroup()
        read.enter()
        DispatchQueue.global(qos: .utility).async {
            data = output.fileHandleForReading.readDataToEndOfFile()
            read.leave()
        }
        if ended.wait(timeout: .now() + timeout) == .timedOut {
            Trace.log("standard access: zeus \(arguments.joined(separator: " ")) gave no answer in \(Int(timeout)) s")
            process.terminate()
            return nil
        }
        // A child that outlives Python (the GitHub CLI) can hold the pipe open: the answer is complete at Python's exit.
        guard read.wait(timeout: .now() + 2) == .success, process.terminationStatus == 0,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let restricted = object["restricted"] as? Bool, let allowed = object["allowed"] as? Bool else { return nil }
        let login = (object["account"] as? [String: Any])?["github_login"] as? String
        // With --check, check_error says why GitHub gave no answer; the other keys still describe the stored answer.
        return Answer(restricted: restricted, allowed: allowed, githubLogin: login,
                      reason: object["check_error"] as? String ?? object["reason"] as? String)
    }
}

/// The access words in place of a way to Standard (after a handover): the content (Switch to Standard) shows only while
/// Standard is open to this person. Try again asks Zeus again, with the GitHub check, so a new grant counts at once.
struct StandardAccessGate<Content: View>: View {
    @ObservedObject var access = StandardAccess.shared
    @ViewBuilder let content: () -> Content

    var body: some View {
        if access.closed {
            VStack(alignment: .trailing, spacing: 6) {
                Text(StandardAccess.message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Try Again") { access.refresh(.check) }
                    if let account = access.answer?.githubLogin { Button("Copy Account Name") { access.copy(account) } }
                }
            }
        } else {
            content()
        }
    }
}

extension ChatTab {
    /// The switch item of the tab's menu; none to Standard while Standard is closed to this person.
    var switchItemTitle: String? {
        let other: ZeusMode = mode == .eu ? .standard : .eu
        return other == .standard && StandardAccess.shared.closed ? nil : "Switch Tab to \(other.title)…"
    }
}
