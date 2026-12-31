// Standalone lab check. Run only on a private, quiescent, thin arm64 Preview.
// Inputs after the path are independent expectations, not discovery or enrollment.
import CryptoKit
import Foundation
import Security

private func reject(_ reason: String) -> Never {
    FileHandle.standardError.write(Data((reason + "\n").utf8))
    exit(1)
}

private func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private let args = CommandLine.arguments
private let preview = "com.jaredchu.FreehandWorkspace.SchedulerPreview"
private let executable = "freehand-workspace"

guard args.count == 5, args[1].hasPrefix("/"), args[1].hasSuffix(".app"),
      args.dropFirst(2).allSatisfy({ value in
          value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
      }) else { reject("Expected absolute Preview.app leafDER-SHA256 main-SHA256 helper-SHA256 (lowercase hex)") }

private func verify(_ target: URL, binary: URL, id: String, expected: String) -> NSDictionary {
    var code: SecStaticCode?, info: CFDictionary?
    let checks = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures)
    guard let bytes = try? Data(contentsOf: binary),
          bytes.starts(with: [0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0, 0, 1]), // thin MH_MAGIC_64, CPU_TYPE_ARM64
          digest(bytes) == expected else { reject("Unexpected build: " + id) }
    guard SecStaticCodeCreateWithPath(target as CFURL, [], &code) == errSecSuccess, let code,
          SecStaticCodeCheckValidity(code, checks, nil) == errSecSuccess,
          SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let info else { reject("Invalid signature: " + id) }
    let fields = info as NSDictionary
    guard fields[kSecCodeInfoIdentifier] as? String == id,
          let certificates = fields[kSecCodeInfoCertificates] as? [SecCertificate],
          let leaf = certificates.first, digest(SecCertificateCopyData(leaf) as Data) == args[2]
    else { reject("Unexpected role or signer: " + id) }
    return fields
}

private let app = URL(fileURLWithPath: args[1], isDirectory: true)
private let main = app.appendingPathComponent("Contents/MacOS/" + executable)
private let helper = app.appendingPathComponent("Contents/Helpers/freehand-schedule-helper")
private let client = verify(app, binary: main, id: preview, expected: args[3])
private let worker = verify(helper, binary: helper, id: preview + ".ScheduleHelper", expected: args[4])
guard let plist = client[kSecCodeInfoPList] as? NSDictionary,
      plist["CFBundleIdentifier"] as? String == preview,
      plist["CFBundleExecutable"] as? String == executable,
      let hash = plist["ScheduleHelperCDHash"] as? Data, hash.count == 20,
      worker[kSecCodeInfoUnique] as? Data == hash else { reject("Unexpected bundle or helper binding") }
print("Preview pair matches supplied fingerprints; no installation or execution authority")
