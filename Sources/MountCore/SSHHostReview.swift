import CMount
import CryptoKit
import Foundation

package struct SSHHostIssue: LocalizedError, Equatable, Sendable {
  package enum Reason: Sendable { case missing, changed, unverified }
  package let reason: Reason
  package let fingerprint: String?
  package init(reason: Reason, fingerprint: String?) {
    self.reason = reason
    self.fingerprint = fingerprint
  }
  package var errorDescription: String? {
    switch reason {
    case .missing:
      L(
        "Chave desconhecida. Confirme o servidor e a porta com o administrador antes de atualizar o known_hosts."
      )
    case .changed:
      L(
        "A chave SSH mudou. Conexão recusada. Confirme a troca com o administrador por outro canal."
      )
    case .unverified:
      L("Não foi possível verificar a chave SSH do servidor. Confira o known_hosts.")
    }
  }
}

/// This short-lived object belongs to a single explicit connection check.
/// The callback runs on the serial transport queue. Neither the server key
/// nor its digest is part of a profile, an activity record or the Keychain.
final class SSHHostReview {
  private(set) var fingerprint: String?
  private(set) var rejection: SSHHostIssue?

  static func digest(_ bytes: Data, encoded: Bool) -> String? {
    guard !bytes.isEmpty, bytes.count <= 16384 else { return nil }
    let key: Data
    if encoded {
      guard let raw = Data(base64Encoded: bytes), !raw.isEmpty else { return nil }
      key = raw
    } else {
      key = bytes
    }
    let value = Data(SHA256.hash(data: key)).base64EncodedString()
    return "SHA256:" + value.replacingOccurrences(of: "=", with: "")
  }

  // libcurl is the authority on trust. Additionally veto a match if
  // the editor cannot display one consistent fingerprint for the check.
  func recordMatch(_ value: String?) -> Bool {
    guard rejection == nil else { return false }
    guard let value, fingerprint == nil || fingerprint == value else {
      rejection = SSHHostIssue(reason: .unverified, fingerprint: nil)
      return false
    }
    fingerprint = value
    return true
  }

  private func record(
    _ result: ssh_host_result, bytes: UnsafePointer<UInt8>?, count: Int,
    encoded: Bool
  ) -> Bool {
    guard rejection == nil else { return false }
    let value = bytes.flatMap { source -> String? in
      guard (1...16384).contains(count) else { return nil }
      return Self.digest(Data(bytes: source, count: count), encoded: encoded)
    }
    switch result {
    case SSH_HOST_MATCH:
      return recordMatch(value)
    case SSH_HOST_MISSING:
      rejection = SSHHostIssue(reason: .missing, fingerprint: value)
    case SSH_HOST_MISMATCH:
      rejection = SSHHostIssue(reason: .changed, fingerprint: value)
    default:
      rejection = SSHHostIssue(reason: .unverified, fingerprint: nil)
    }
    return false
  }

  func attach(_ handle: OpaquePointer) {
    channel_review_host(
      handle,
      { context, result, bytes, count, encoded in
        guard let context else { return 0 }
        let review = Unmanaged<SSHHostReview>.fromOpaque(context).takeUnretainedValue()
        return review.record(result, bytes: bytes, count: count, encoded: encoded != 0) ? 1 : 0
      }, Unmanaged.passUnretained(self).toOpaque())
  }
}
