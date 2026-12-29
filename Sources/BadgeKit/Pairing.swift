import Foundation
import Security

extension IndicatorService {
  /// An ad-hoc identifier alone does not identify a particular executable.
  /// Pin the peer to the code directory of the paired executable on disk.
  package static func requirement(for url: URL, identifier: String) -> String? {
    guard identifier == plugin || identifier == app else { return nil }
    var code: SecStaticCode?
    guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
      let code
    else { return nil }
    var raw: CFDictionary?
    guard
      SecCodeCopySigningInformation(
        code, SecCSFlags(rawValue: kSecCSSigningInformation),
        &raw) == errSecSuccess, let info = raw as? [String: Any],
      info[kSecCodeInfoIdentifier as String] as? String == identifier,
      let hash = info[kSecCodeInfoUnique as String] as? Data, hash.count == 20
    else { return nil }
    let hex = hash.map { String(format: "%02x", $0) }.joined()
    let text = "identifier \"\(identifier)\" and cdhash H\"\(hex)\""
    var parsed: SecRequirement?
    guard SecRequirementCreateWithString(text as CFString, [], &parsed) == errSecSuccess,
      let parsed, SecStaticCodeCheckValidity(code, [], parsed) == errSecSuccess
    else { return nil }
    return text
  }

  package static func approve(_ connection: NSXPCConnection, requirement: String) {
    connection.setCodeSigningRequirement(requirement)
    connection.exportedInterface = NSXPCInterface(with: IndicatorView.self)
    connection.remoteObjectInterface = NSXPCInterface(with: IndicatorHost.self)
  }

  package static func configure(_ connection: NSXPCConnection, requirement: String) {
    connection.setCodeSigningRequirement(requirement)
    connection.exportedInterface = NSXPCInterface(with: IndicatorHost.self)
    connection.remoteObjectInterface = NSXPCInterface(with: IndicatorView.self)
  }
}
