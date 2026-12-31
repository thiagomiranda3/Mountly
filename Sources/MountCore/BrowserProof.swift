import CryptoKit
import Foundation
import Security

/// One verifier per browser session. Neither the verifier nor OAuth state
/// is a persistent credential or part of a connection/export.
enum BrowserProof {
  private static func encode(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  }

  static func random() throws -> String {
    var bytes = Data(count: 32)
    guard
      bytes.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) })
        == errSecSuccess
    else { throw CloudIdentity.unverified }
    return encode(bytes)
  }

  static func challenge(_ verifier: String) -> String {
    encode(Data(SHA256.hash(data: Data(verifier.utf8))))
  }
}
