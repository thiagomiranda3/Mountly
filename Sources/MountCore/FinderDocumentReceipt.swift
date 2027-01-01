import CryptoKit
import Foundation

/// Only an observed pair of closed files from one AppKit save qualifies.
/// The two independent receipts are still usable if either update fails.
/// No directory scan or search by temporary name is needed for recovery.
struct FinderDocumentReceipt: Sendable {
  static let prefix = "editor-pair/1/"
  let document: String
  let attributes: String
  let state: String

  static var invalid: Failure {
    Failure(
      L(
        "Não foi possível conferir o documento e os atributos juntos. Preserve as pendências e salve os arquivos separadamente."
      ), 412)
  }

  private static func valid(_ identifier: String) -> Bool {
    UUID(uuidString: identifier)?.uuidString == identifier
  }

  init?(_ record: PendingUpload) {
    guard record.state.utf8.starts(with: Self.prefix.utf8),
      record.state.utf8.count == Self.prefix.utf8.count + 36 + 1 + 36 + 1 + 64,
      record.sealedUpload?.count == 32, let wrapper = parent(record.path).remoteName,
      FinderSaveFolder.recognizes(wrapper), FinderDocumentSave.destination(record.path) != nil
    else { return nil }
    let parts = record.state.dropFirst(Self.prefix.count).split(
      separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 3, parts[2].utf8.count == 64,
      parts[2].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { return nil }
    document = String(parts[0])
    attributes = String(parts[1])
    guard document != attributes, Self.valid(document), Self.valid(attributes) else { return nil }
    let id = record.id.lastPathComponent
    if id == document {
      guard FinderAtomicCompanion.sidecar(record.path) != nil else { return nil }
    } else {
      guard id == attributes, FinderAtomicCompanion.main(record.path) != nil else { return nil }
    }
    state = record.state
  }

  init(document text: PendingUpload, attributes metadata: PendingUpload) throws {
    document = text.id.lastPathComponent
    attributes = metadata.id.lastPathComponent
    guard Self.valid(document), Self.valid(attributes), document != attributes,
      text.id.deletingLastPathComponent() == metadata.id.deletingLastPathComponent(),
      let wrapper = parent(text.path).remoteName, FinderSaveFolder.recognizes(wrapper),
      let target = text.documentDestination, let companion = metadata.documentDestination,
      FinderAtomicCompanion.sidecar(text.path)?.utf8.elementsEqual(metadata.path.utf8) == true,
      FinderAtomicCompanion.sidecar(target)?.utf8.elementsEqual(companion.utf8) == true,
      let first = text.sealedUpload, let second = metadata.sealedUpload,
      first.count == 32, second.count == 32
    else { throw Self.invalid }
    var digest = SHA256()
    for field in [document, attributes, text.path, metadata.path, target, companion] {
      digest.update(data: Data((field + "\0").utf8))
    }
    digest.update(data: first)
    digest.update(data: second)
    state = Self.prefix + document + "/" + attributes + "/" + lowerHex(digest.finalize())
    if text.state.hasPrefix(Self.prefix) || metadata.state.hasPrefix(Self.prefix) {
      guard text.state == state, metadata.state == state else { throw Self.invalid }
    }
  }

  static func requireAppleDouble(_ file: URL) throws {
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else { throw invalid }
    defer { close(fd) }
    var s = stat()
    var header = Data(count: 50)
    guard fstat(fd, &s) == 0, s.st_mode & S_IFMT == S_IFREG, s.st_nlink == 1,
      header.withUnsafeMutableBytes({ pread(fd, $0.baseAddress, $0.count, 0) }) == 50,
      FinderAtomicCompanion.recognizes(header, size: s.st_size)
    else { throw invalid }
  }
}

extension PendingUpload {
  package var pairedDocument: String? {
    guard let pair = FinderDocumentReceipt(self), pair.document == id.lastPathComponent else {
      return nil
    }
    return documentDestination
  }

  package var attributesOfDocument: String? {
    guard let pair = FinderDocumentReceipt(self), pair.attributes == id.lastPathComponent,
      let destination = documentDestination
    else { return nil }
    return FinderAtomicCompanion.main(destination)
  }

  // Never default to a hidden ._ file on a Mac. Keep the raw bytes
  // visible under a distinct name even for a near-limit filename.
  static func recoveredNames(for name: String) -> (document: String, attributes: String) {
    let visible = name.utf8.first == 46 ? L("Recuperado") + name : name
    let document = validComponent(visible) ? visible : L("Recuperado")
    let companion = document + ".appledouble"
    return (document, validComponent(companion) ? companion : L("Atributos") + ".appledouble")
  }

  package var attributesCopyName: String? {
    guard let name = attributesOfDocument?.remoteName else { return nil }
    return Self.recoveredNames(for: name).attributes
  }
}
