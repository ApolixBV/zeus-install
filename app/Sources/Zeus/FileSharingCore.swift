import CryptoKit
import Foundation

// The app's side of shared cleared files (zeus references/zeus-editor.md, "Share scan" and the legacy-vault approval).
// Zeus only verifies: it holds the public key of this app and checks the signed records below. The private key stays in
// the app's keychain item, so no Claude session in any mode can sign an approval or an activation.
// This file uses no other file of the app, so the unit test (app/test/file-sharing) builds it alone.

/// The message that Zeus verifies (zeus scripts/file_trust.py `message`): each field as UTF-8 with a 4-byte big-endian length
/// in front, so that no two lists of fields give the same bytes.
enum SignedMessage {
    static func encode(_ fields: [String]) -> Data {
        var data = Data()
        for field in fields {
            let bytes = Array(field.utf8)
            var length = UInt32(bytes.count).bigEndian
            withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
            data.append(contentsOf: bytes)
        }
        return data
    }
}

/// An Ed25519 signer (RFC 8032), the signature as 128 hex digits. CryptoKit adds randomness to each signature, so two
/// signatures of one message differ; each one verifies with the public key.
struct AppSigner {
    let key: Curve25519.Signing.PrivateKey

    init(seed: [UInt8]) throws { key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(seed)) }

    static func newSeed() -> [UInt8] { Array(Curve25519.Signing.PrivateKey().rawRepresentation) }

    var publicKeyHex: String { Self.hex(key.publicKey.rawRepresentation) }

    func sign(_ fields: [String]) throws -> String { Self.hex(try key.signature(for: SignedMessage.encode(fields))) }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
}

/// `json.dumps(value, sort_keys=True)` of Python, which Zeus signs for the file policy and compares as text. Only ASCII strings,
/// integers, booleans, arrays, and objects: anything else gives nil, and the versions are then not compatible.
enum PythonJSON {
    static func sorted(_ value: Any) -> String? {
        if let text = value as? String { return string(text) }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
            let text = number.stringValue
            return text.allSatisfy { $0.isNumber || $0 == "-" } ? text : nil
        }
        if let list = value as? [Any] {
            let items = list.map(sorted)
            return items.contains(where: { $0 == nil }) ? nil : "[" + items.compactMap { $0 }.joined(separator: ", ") + "]"
        }
        if let object = value as? [String: Any] {
            var parts: [String] = []
            for name in object.keys.sorted() {
                guard let key = string(name), let item = sorted(object[name]!) else { return nil }
                parts.append(key + ": " + item)
            }
            return "{" + parts.joined(separator: ", ") + "}"
        }
        return nil
    }

    private static func string(_ text: String) -> String? {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 { out += String(format: "\\u%04x", scalar.value) } else if scalar.value > 0x7E { return nil } else { out.unicodeScalars.append(scalar) }
            }
        }
        return out + "\""
    }
}

/// What the installed Zeus and Zeus Editor must have before the app retires the live vault and the handover.
struct ZeusVersions: Equatable {
    /// The Zeus Editor contract of Zeus (`version`, `contract`).
    let contract: Int
    /// `file_policy` of `version` as Python prints it with sorted keys: the text the activation record signs.
    let policy: String
}

enum Compatibility: Equatable {
    case compatible(ZeusVersions)
    case incompatible(String)

    /// Zeus contract 7 has `file_policy.attachment_keys` and the signed legacy review. The activation record attests that the Editor
    /// fits the Zeus contract, which the app checked only for this one: a newer Zeus stays on the old boundary until the app knows it.
    static let minimumZeusContract = 7
    /// A Zeus Editor of contract 6 declares `ZEUS_CHAT_FILES=1` and admits attachments; only one that knows the key list
    /// (`editorKnowsKeyList`) keeps admitted files readable across its restarts.
    static let minimumEditorContract = 6
    static let requiredEnvironment = ["ZEUS_CHAT_LAUNCH", "ZEUS_CHAT_FILES"]

    static func evaluate(zeusVersion: [String: Any]?, editorContract: Int, editorKnowsKeyList: Bool) -> Compatibility {
        guard let version = zeusVersion else { return .incompatible("Zeus did not report its version.") }
        guard let contract = version["contract"] as? Int, contract >= minimumZeusContract else {
            return .incompatible("Zeus is older than the shared file policy (contract \(minimumZeusContract)). Run the Zeus setup to update it.")
        }
        guard contract == minimumZeusContract else { return .incompatible("Zeus is newer than this app knows. Update the Zeus app.") }
        guard let policy = version["file_policy"] as? [String: Any], policy["attachments"] as? Int == 1,
              let keys = policy["attachment_keys"] as? Int, keys >= 16,
              let environment = policy["env"] as? [String], requiredEnvironment.allSatisfy(environment.contains),
              let text = PythonJSON.sorted(policy)
        else { return .incompatible("Zeus does not report the file policy that the app knows.") }
        guard editorContract >= minimumEditorContract else {
            return .incompatible("Zeus Editor is older than the shared file policy (contract \(minimumEditorContract)). Run the Zeus setup to update it.")
        }
        guard editorKnowsKeyList else { return .incompatible("Zeus Editor does not keep its attachment keys across a restart. Run the Zeus setup to update it.") }
        return .compatible(ZeusVersions(contract: contract, policy: text))
    }
}

/// What the app remembers between runs (`file-sharing.json` in the app folder).
struct TransitionState: Codable, Equatable {
    /// The app run (`ZEUS_APP_RUN`) that first saw these compatible versions. Zeus Editor and Zeus apply a new policy only to a
    /// session that starts after it, so the activation waits for a later app run.
    var seenRun: String?
    var seenContract: Int?
    var seenPolicy: String?
    /// The consented switch of isolated EU off, which a rollback undoes.
    var retirement: Retirement?
    /// The person went back to isolated EU: the app does not turn isolation off again by itself.
    var keepIsolation: Bool?
    /// The copy of the old vault's cleared files was tried at a start.
    var legacyCopyTried: Bool?

    struct Retirement: Codable, Equatable {
        /// The profile file that the app changed, its text before, and its text after.
        var profile: String
        var original: String
        var written: String
    }
}

enum TransitionStep: Equatable {
    /// Not active: the versions are not compatible (the reason), and every earlier activation record is removed.
    case off(String)
    /// Compatible, but the profile still runs isolated EU: the user decides (`FileSharing.retireIsolation`).
    case needsIsolationChoice
    case waitingForRestart
    case activate(ZeusVersions)
}

enum Transition {
    /// The next step for the versions that run now. Pure: the caller writes or removes the records.
    static func step(_ state: inout TransitionState, compatibility: Compatibility, isolation: Bool, run: String) -> TransitionStep {
        guard case let .compatible(versions) = compatibility else {
            state.seenRun = nil
            state.seenContract = nil
            state.seenPolicy = nil
            if case let .incompatible(reason) = compatibility { return .off(reason) }
            return .off("")
        }
        if isolation { return .needsIsolationChoice }
        let same = state.seenContract == versions.contract && state.seenPolicy == versions.policy
        if state.seenRun == nil || !same {
            state.seenRun = run
            state.seenContract = versions.contract
            state.seenPolicy = versions.policy
            return .waitingForRestart
        }
        return state.seenRun == run ? .waitingForRestart : .activate(versions)
    }

    /// The consented change of the profile makes the policy new: the activation waits for the next app run.
    static func markChanged(_ state: inout TransitionState, versions: ZeusVersions, run: String) {
        state.seenRun = run
        state.seenContract = versions.contract
        state.seenPolicy = versions.policy
    }
}

/// The records that Zeus reads in `~/.zeus` (outside the EU vault mount): the public key, the activation record and the approvals.
struct SharedFileRecords {
    let folder: String

    var publicKeyPath: String { folder + "/legacy-app-public-key" }
    var activationPath: String { folder + "/legacy-activation.json" }
    var approvalsFolder: String { folder + "/legacy-approvals" }

    struct Failure: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Publishes the public key once (the same key again changes nothing).
    func publish(_ signer: AppSigner) throws {
        try prepare(folder)
        try write(Data((signer.publicKeyHex + "\n").utf8), to: publicKeyPath)
    }

    func writeActivation(_ versions: ZeusVersions, signer: AppSigner) throws {
        let signature = try signer.sign(["legacy-activation", String(versions.contract), versions.policy, "restarted"])
        // Zeus compares the Zeus Editor's contract and policy with its own: the app records the Zeus Editor it verified as equal to them.
        let record: [String: Any] = ["contract": versions.contract, "file_policy": versions.policy, "editor_contract": versions.contract,
                                     "editor_file_policy": versions.policy, "restarted": true, "signature": signature]
        try publish(signer)
        try write(try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]), to: activationPath)
    }

    /// The activation record on disk is Zeus's and carries a valid signature of the published key for exactly these versions. It
    /// needs no private key, so a check at each app start never reads the keychain.
    func activationIsCurrent(_ versions: ZeusVersions) -> Bool {
        guard let keyText = FileManager.default.contents(atPath: publicKeyPath).flatMap({ String(data: $0, encoding: .utf8) }),
              let key = Self.bytes(keyText.trimmingCharacters(in: .whitespacesAndNewlines)),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
              let data = FileManager.default.contents(atPath: activationPath), !isLink(activationPath),
              let record = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              record["contract"] as? Int == versions.contract, record["file_policy"] as? String == versions.policy,
              record["editor_contract"] as? Int == versions.contract, record["editor_file_policy"] as? String == versions.policy,
              record["restarted"] as? Bool == true, let signature = (record["signature"] as? String).flatMap(Self.bytes)
        else { return false }
        return publicKey.isValidSignature(signature, for: SignedMessage.encode(["legacy-activation", String(versions.contract), versions.policy, "restarted"]))
    }

    private static func bytes(_ hex: String) -> Data? {
        guard hex.count % 2 == 0, hex.allSatisfy({ $0.isHexDigit }) else { return nil }
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            data.append(UInt8(hex[index ..< next], radix: 16)!)
            index = next
        }
        return data
    }

    func removeActivation() throws {
        var info = stat()
        guard lstat(activationPath, &info) == 0 else { return }
        guard unlink(activationPath) == 0 else { throw Failure(message: "The app could not remove the sharing record.") }
    }

    var hasActivation: Bool {
        var info = stat()
        return lstat(activationPath, &info) == 0
    }

    /// The consultant's approval of one reviewed legacy file (`handoff legacy <project> --review <id>` printed its digest).
    func writeApproval(project: String, id: String, sha256: String, signer: AppSigner) throws {
        guard project.range(of: #"^[a-z0-9][a-z0-9-]{0,63}$"#, options: .regularExpression) != nil,
              id.range(of: #"^vault:[0-9a-f]{8}$"#, options: .regularExpression) != nil,
              sha256.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil
        else { throw Failure(message: "The approval names a project, file or digest that Zeus does not know.") }
        let signature = try signer.sign(["legacy-approval", project, id, sha256])
        let record: [String: Any] = ["project": project, "id": id, "sha256": sha256, "signature": signature]
        try publish(signer)
        try prepare(approvalsFolder)
        let name = "\(project)--\(id.dropFirst("vault:".count)).json"
        try write(try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]), to: approvalsFolder + "/" + name)
    }

    func removeApproval(project: String, id: String) {
        unlink("\(approvalsFolder)/\(project)--\(id.dropFirst("vault:".count)).json")
    }

    /// A plain folder of the user, owner only, never a link.
    private func prepare(_ path: String) throws {
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
            throw Failure(message: "\(path) is not a plain folder of yours.")
        }
        chmod(path, 0o700)
    }

    /// Writes a new file beside the target and renames it over the target, so that Zeus never reads half a record. A target that is a
    /// link is replaced by the new file, never followed.
    private func write(_ data: Data, to path: String) throws {
        if let current = FileManager.default.contents(atPath: path), current == data, !isLink(path) { return }
        let temporary = path + ".tmp-\(getpid())"
        unlink(temporary)
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Failure(message: "The app could not write \(path).") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do { try handle.write(contentsOf: data) } catch {
            unlink(temporary)
            throw Failure(message: "The app could not write \(path).")
        }
        guard rename(temporary, path) == 0 else {
            unlink(temporary)
            throw Failure(message: "The app could not write \(path).")
        }
    }

    private func isLink(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
    }
}

/// The change of the EU launch profile that turns isolated EU off, and its undo. The profile is a file of Zeus Editor, so the app
/// changes only `isolation`, keeps the other fields, and undoes the change only while the file still has the text that it wrote.
enum ProfileSwitch {
    struct Failure: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func isolationOff(profileText: String) throws -> String {
        guard let data = profileText.data(using: .utf8), var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["isolation"] as? Bool == true
        else { throw Failure(message: "The EU profile does not turn isolation on.") }
        object["isolation"] = false
        let out = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: out, as: UTF8.self) + "\n"
    }
}
