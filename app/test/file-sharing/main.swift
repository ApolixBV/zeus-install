import Foundation

// Unit test of FileSharingCore.swift. The intent: the approved plan retires the live vault only on compatible Zeus and Zeus Editor
// versions, after a restart, with records that only the app can sign and Zeus can verify.

var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
    print(ok ? "  PASS \(name)" : "  FAIL \(name)\(detail().isEmpty ? "" : ": \(detail())")")
    if !ok { failures += 1 }
}

func bytes(_ hex: String) -> [UInt8] { stride(from: 0, to: hex.count, by: 2).map { UInt8(hex.dropFirst($0).prefix(2), radix: 16)! } }

// The signed message: each field with a 4-byte big-endian length (zeus file_trust.message), worked out by hand for "a", "bc".
check("the message has a length before each field", AppSigner.hex(SignedMessage.encode(["a", "bc"])) == "0000000161000000026263")
check("an empty field is its length alone", AppSigner.hex(SignedMessage.encode(["", "é"])) == "00000000" + "00000002" + "c3a9")

// RFC 8032 section 7.1, test 1: the algorithm is the one that Zeus verifies.
let rfc = try! AppSigner(seed: bytes("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"))
check("the public key of the RFC 8032 test 1", rfc.publicKeyHex == "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")
let rfcSignature = bytes("e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b")
check("the key accepts the signature of the RFC 8032 test 1", rfc.key.publicKey.isValidSignature(Data(rfcSignature), for: Data()))
check("the key refuses that signature for another message", !rfc.key.publicKey.isValidSignature(Data(rfcSignature), for: Data([1])))
/// Whether `signature` (hex) is a valid signature of the fields by the app key.
func verifies(_ signature: String, _ fields: [String], key: AppSigner = rfc) -> Bool {
    key.key.publicKey.isValidSignature(Data(bytes(signature)), for: SignedMessage.encode(fields))
}
let sample = try! rfc.sign(["x"])
check("a signature has 128 hex digits and verifies for its fields only", sample.count == 128 && verifies(sample, ["x"]) && !verifies(sample, ["y"]) && !verifies(sample, ["x", ""]))
check("another key does not verify it", !verifies(sample, ["x"], key: try! AppSigner(seed: Array(repeating: 7, count: 32))))

// The file policy that `zeus version` prints, as Python's json.dumps(..., sort_keys=True) writes it.
let policyObject: [String: Any] = ["attachments": 1, "attachment_keys": 16, "env": ["ZEUS_CHAT_LAUNCH", "ZEUS_CHAT_FILES"]]
let policyText = #"{"attachment_keys": 16, "attachments": 1, "env": ["ZEUS_CHAT_LAUNCH", "ZEUS_CHAT_FILES"]}"#
check("the policy text is Python's sorted JSON", PythonJSON.sorted(policyObject) == policyText, PythonJSON.sorted(policyObject) ?? "nil")
check("a boolean is true, not 1", PythonJSON.sorted(["a": true, "b": 1]) == #"{"a": true, "b": 1}"#)
check("a quote and a backslash are escaped", PythonJSON.sorted("a\"b\\c") == #""a\"b\\c""#)
check("a non-ASCII string is not written (Python would escape it)", PythonJSON.sorted("é") == nil)

// The version gate.
func version(contract: Any = 7, policy: Any? = policyObject) -> [String: Any] {
    var value: [String: Any] = ["format": 1, "contract": contract, "commit": "abc"]
    if let policy { value["file_policy"] = policy }
    return value
}
let good = Compatibility.evaluate(zeusVersion: version(), editorContract: 6, editorKnowsKeyList: true)
check("Zeus 7 and an Editor with the key list are compatible", good == .compatible(ZeusVersions(contract: 7, policy: policyText)))
func incompatible(_ value: Compatibility) -> Bool { if case .incompatible = value { return true } else { return false } }
check("Zeus without a version answer is not compatible", incompatible(.evaluate(zeusVersion: nil, editorContract: 6, editorKnowsKeyList: true)))
check("a Zeus of contract 8 stays on the old boundary until the app knows it", incompatible(.evaluate(zeusVersion: version(contract: 8), editorContract: 6, editorKnowsKeyList: true)))
check("Zeus contract 6 is not compatible", incompatible(.evaluate(zeusVersion: version(contract: 6), editorContract: 6, editorKnowsKeyList: true)))
check("Zeus without file_policy is not compatible", incompatible(.evaluate(zeusVersion: version(policy: nil), editorContract: 6, editorKnowsKeyList: true)))
check("a policy with fewer Editor keys is not compatible",
      incompatible(.evaluate(zeusVersion: version(policy: ["attachments": 1, "attachment_keys": 1, "env": ["ZEUS_CHAT_LAUNCH", "ZEUS_CHAT_FILES"]]),
                             editorContract: 6, editorKnowsKeyList: true)))
check("a policy that misses a launch variable is not compatible",
      incompatible(.evaluate(zeusVersion: version(policy: ["attachments": 1, "attachment_keys": 16, "env": ["ZEUS_CHAT_LAUNCH"]]),
                             editorContract: 6, editorKnowsKeyList: true)))
check("an Editor of contract 5 is not compatible", incompatible(.evaluate(zeusVersion: version(), editorContract: 5, editorKnowsKeyList: true)))
check("an Editor without the key list is not compatible", incompatible(.evaluate(zeusVersion: version(), editorContract: 6, editorKnowsKeyList: false)))
check("an Editor that never reported its contract is not compatible", incompatible(.evaluate(zeusVersion: version(), editorContract: 0, editorKnowsKeyList: true)))

// The restart rule.
let versions = ZeusVersions(contract: 7, policy: policyText)
var state = TransitionState()
check("the first compatible run waits for a restart", Transition.step(&state, compatibility: good, isolation: false, run: "run-1") == .waitingForRestart)
check("the same run still waits", Transition.step(&state, compatibility: good, isolation: false, run: "run-1") == .waitingForRestart)
check("a later run activates", Transition.step(&state, compatibility: good, isolation: false, run: "run-2") == .activate(versions))
check("a later run activates again, with the same answer", Transition.step(&state, compatibility: good, isolation: false, run: "run-3") == .activate(versions))
let newer = Compatibility.compatible(ZeusVersions(contract: 8, policy: policyText))
check("another contract starts the wait again", Transition.step(&state, compatibility: newer, isolation: false, run: "run-4") == .waitingForRestart)
check("an update that makes the versions incompatible turns it off", Transition.step(&state, compatibility: .incompatible("old"), isolation: false, run: "run-5") == .off("old")
      && state.seenRun == nil)
check("after it, the next compatible run waits again", Transition.step(&state, compatibility: good, isolation: false, run: "run-6") == .waitingForRestart)
var isolated = TransitionState()
check("an isolated profile never activates and records no sight",
      Transition.step(&isolated, compatibility: good, isolation: true, run: "run-1") == .needsIsolationChoice
      && Transition.step(&isolated, compatibility: good, isolation: true, run: "run-2") == .needsIsolationChoice && isolated.seenRun == nil)
Transition.markChanged(&isolated, versions: versions, run: "run-3")
check("the consented switch of the profile waits for a restart, then activates",
      Transition.step(&isolated, compatibility: good, isolation: false, run: "run-3") == .waitingForRestart
      && Transition.step(&isolated, compatibility: good, isolation: false, run: "run-4") == .activate(versions))

// The records in ~/.zeus.
let folder = ProcessInfo.processInfo.environment["ZEUS_TEST_RECORDS"]!
let records = SharedFileRecords(folder: folder)
func mode(_ path: String) -> Int { Int((try? FileManager.default.attributesOfItem(atPath: path))?[.posixPermissions] as? Int ?? -1) }
let publicKeyFile = rfc.publicKeyHex + "\n"
do {
    check("there is no activation before it is written", !records.hasActivation)
    try records.writeActivation(versions, signer: rfc)
    let activation = (try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: records.activationPath)))) as! [String: Any]
    check("the activation record names the contract, the policy, the restart and a signature",
          activation["contract"] as? Int == 7 && activation["file_policy"] as? String == policyText && activation["editor_contract"] as? Int == 7
          && activation["editor_file_policy"] as? String == policyText && activation["restarted"] as? Bool == true
          && verifies(activation["signature"] as? String ?? "", ["legacy-activation", "7", policyText, "restarted"]))
    check("the public key file holds the 64 hex digits of the app key", (try String(contentsOfFile: records.publicKeyPath, encoding: .utf8)) == publicKeyFile)
    check("the key and the record are owner only", mode(records.publicKeyPath) == 0o600 && mode(records.activationPath) == 0o600 && mode(folder) == 0o700)
    try records.writeActivation(versions, signer: rfc)
    check("writing the same record again leaves one record and no temporary file",
          Set(try FileManager.default.contentsOfDirectory(atPath: folder)) == ["legacy-app-public-key", "legacy-activation.json"])
    try records.writeApproval(project: "acme", id: "vault:0a1b2c3d", sha256: String(repeating: "a", count: 64), signer: rfc)
    let approval = (try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: records.approvalsFolder + "/acme--0a1b2c3d.json")))) as! [String: Any]
    check("the approval is named by project and id and signs both and the digest",
          verifies(approval["signature"] as? String ?? "", ["legacy-approval", "acme", "vault:0a1b2c3d", String(repeating: "a", count: 64)]))
    check("the approval folder is owner only", mode(records.approvalsFolder) == 0o700)
    for (project, id, digest) in [("../acme", "vault:0a1b2c3d", String(repeating: "a", count: 64)), ("acme", "vault:../x", String(repeating: "a", count: 64)),
                                  ("acme", "vault:0a1b2c3d", "abc"), ("Acme", "vault:0a1b2c3d", String(repeating: "a", count: 64))] {
        var refused = false
        do { try records.writeApproval(project: project, id: id, sha256: digest, signer: rfc) } catch { refused = true }
        check("an approval for \(project) \(id) \(digest.prefix(3)) is refused", refused)
    }
    check("a refused approval writes nothing", try FileManager.default.contentsOfDirectory(atPath: records.approvalsFolder) == ["acme--0a1b2c3d.json"])

    // A link where the record goes is replaced, never followed.
    let outside = folder + "-outside"
    try "keep\n".write(toFile: outside, atomically: true, encoding: .utf8)
    check("the record on disk is current for its versions only", records.activationIsCurrent(versions)
          && !records.activationIsCurrent(ZeusVersions(contract: 8, policy: policyText)) && !records.activationIsCurrent(ZeusVersions(contract: 7, policy: "{}")))
    let otherKey = try AppSigner(seed: Array(repeating: 9, count: 32))
    try records.writeActivation(versions, signer: otherKey)
    try records.publish(rfc)
    check("a record signed by another key than the published one is not current", !records.activationIsCurrent(versions))
    try records.removeActivation()
    try records.writeActivation(versions, signer: rfc)
    try records.removeActivation()
    symlink(outside, records.activationPath)
    try records.writeActivation(versions, signer: rfc)
    check("a link at the record's path is replaced, and its target is not written", (try String(contentsOfFile: outside, encoding: .utf8)) == "keep\n"
          && !(((try? FileManager.default.destinationOfSymbolicLink(atPath: records.activationPath)) != nil)))
    try FileManager.default.removeItem(atPath: outside)
    try records.removeActivation()
    check("the activation record can be removed, and removing it again is fine", !records.hasActivation && (try? records.removeActivation()) != nil)
    try records.writeActivation(versions, signer: rfc)
} catch {
    check("the records are written", false, "\(error)")
}

// The profile change.
let profile = #"{"schema": 1, "vertex_project": "p", "editor_state_dir": "~/.zeus/eu/editor", "isolation": true, "models": [{"id": "a", "default": true}]}"#
if let changed = try? ProfileSwitch.isolationOff(profileText: profile),
   let object = (try? JSONSerialization.jsonObject(with: Data(changed.utf8))) as? [String: Any] {
    check("the switch sets isolation false and keeps every other field", object["isolation"] as? Bool == false && object["editor_state_dir"] as? String == "~/.zeus/eu/editor"
          && object["vertex_project"] as? String == "p" && (object["models"] as? [[String: Any]])?.count == 1 && object["schema"] as? Int == 1)
    check("a path with a slash is not escaped", changed.contains("~/.zeus/eu/editor") && !changed.contains("\\/"))
} else { check("the switch changes a profile with isolation on", false) }
check("the switch refuses a profile without isolation", (try? ProfileSwitch.isolationOff(profileText: #"{"schema": 1, "isolation": false}"#)) == nil)
check("the switch refuses text that is not a profile", (try? ProfileSwitch.isolationOff(profileText: "not json")) == nil)

print(failures == 0 ? "file sharing: ok" : "file sharing: \(failures) failed")
exit(failures == 0 ? 0 : 1)
