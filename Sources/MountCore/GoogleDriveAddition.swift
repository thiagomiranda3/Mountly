import Foundation

struct GoogleDriveAddition: Sendable, Equatable {
  let file: GoogleDriveID
  let name, owner: String
  let size: Int64
  let fingerprint: Data

  static func fileName(_ raw: String) throws -> String {
    let name = raw.precomposedStringWithCanonicalMapping
    guard validComponent(name), !name.utf8.contains(58), !name.utf8.contains(92),
      name.utf8.first != 46, name.utf8.last != 46,
      name == name.trimmingCharacters(in: .whitespacesAndNewlines),
      !name.unicodeScalars.contains(where: { $0.properties.isDefaultIgnorableCodePoint })
    else {
      throw Failure(L("Escolha um nome de arquivo visível, sem barras nem espaços nas pontas."))
    }
    return name
  }

  init(_ file: GoogleDriveID, name: String, source: CloudCopySource, owner: String) throws {
    guard source.service == .googleDrive else { throw GoogleDriveIssue.invalid }
    try self.init(
      file, name: name, size: source.size, fingerprint: source.fingerprint, owner: owner)
  }

  init(_ file: GoogleDriveID, name: String, size: Int64, fingerprint: Data, owner: String) throws {
    guard (1...CloudCopySource.chunkedLimit).contains(size), fingerprint.count == 32,
      !owner.isEmpty
    else { throw GoogleDriveIssue.invalid }
    self.file = file
    self.name = try Self.fileName(name)
    self.owner = owner
    self.size = size
    self.fingerprint = fingerprint
  }

  func version(_ data: Data) throws -> GoogleDriveVersion {
    try GoogleDriveVersion(data, file: file, name: name, owner: owner)
  }

  func compare(_ http: GoogleDriveHTTP, receipt: GoogleDriveVersion?) throws
    -> GoogleDriveCopyPermit.Comparison
  {
    // 404 can mean the app lost permission. It does not prove absence.
    guard let before = try http.version(self) else { return .unavailable }
    guard receipt == nil || receipt == before else { return .changed }
    guard before.size == size else { return .different }
    if let checksum = before.checksum,
      checksum != fingerprint.map({ String(format: "%02x", $0) }).joined()
    {
      return .different
    }
    let content = try http.digest(self)
    guard try http.version(self) == before else { return .changed }
    return content == fingerprint ? .matches : .different
  }
}
