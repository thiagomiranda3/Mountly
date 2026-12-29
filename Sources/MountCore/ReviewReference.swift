import CryptoKit
import Foundation

extension EditSession {
  /// Reference material is local to this review. A successful check pins
  /// the exact digest already required by staging and publication.
  package enum ReviewReference: Sendable {
    case file(URL)
    case folder(URL)
    case checksum(String)
    case manifest(URL)
  }

  package func bindForReview(_ changes: [Change], against reference: ReviewReference) throws
    -> [Change]
  {
    guard !publishing, !comparing, !preparing, let device, !changes.isEmpty,
      changes.allSatisfy({ $0.session == identity && !$0.automatic })
    else { throw invalid }
    let paths = Set(changes.map(\.path))
    guard paths.count == changes.count else { throw changed }
    try checkShadow()
    try Task.checkCancellation()
    let expected = try reference.digests(for: changes, excluding: device)
    let reviewed = try bindForReview(changes)
    for change in reviewed {
      try Task.checkCancellation()
      guard let hash = expected[change.path], change.reviewedContent == hash else {
        throw ReviewReference.mismatch(change.path)
      }
    }
    try checkShadow()
    return reviewed
  }
}

extension EditSession.ReviewReference {
  static var invalid: Failure {
    Failure(L("Escolha uma referência em outro disco local. Use arquivos comuns, sem links."), 412)
  }
  static var invalidDigest: Failure {
    Failure(L("Use 64 dígitos hexadecimais para o SHA-256."), 412)
  }
  static var invalidManifest: Failure {
    Failure(
      L("A lista SHA-256 contém uma linha inválida ou repetida. Confira os caminhos relativos."),
      412)
  }
  static func mismatch(_ path: String) -> Failure {
    Failure(L("O conteúdo difere da referência. Envio bloqueado.") + " " + path, 412)
  }

  private struct Identity: Equatable {
    let device: dev_t
    let inode: ino_t
    let stamp: EditSession.Stamp
    let change: time_t
    let nanos: Int
    init(_ file: stat) {
      device = file.st_dev
      inode = file.st_ino
      stamp = EditSession.Stamp(file)
      change = file.st_ctimespec.tv_sec
      nanos = file.st_ctimespec.tv_nsec
    }
  }

  /// Resolve just the user-selected parent. Never resolve a child of a
  /// selected tree through a link. Darwin can spell /private/var as /var.
  static func localPath(_ url: URL, folder: Bool) throws -> URL {
    try Task.checkCancellation()
    guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
      !url.lastPathComponent.isEmpty,
      url.query == nil, url.fragment == nil
    else { throw invalid }
    var s = stat()
    guard lstat(url.path, &s) == 0, s.st_mode & S_IFMT == (folder ? S_IFDIR : S_IFREG) else {
      throw invalid
    }
    let parent = folder ? url : url.deletingLastPathComponent()
    guard let path = realpath(parent.path, nil) else { throw invalid }
    defer { free(path) }
    let base = URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
    let result =
      folder ? base : base.appendingPathComponent(url.lastPathComponent, isDirectory: false)
    var current = stat()
    guard lstat(result.path, &current) == 0, Identity(current) == Identity(s) else { throw invalid }
    return result
  }

  static func read(
    _ url: URL, excluding device: dev_t, bytes: Int64? = nil, selected: String? = nil,
    consume: (UnsafeRawBufferPointer) throws -> Void
  ) throws {
    try Task.checkCancellation()
    let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw invalid }
    defer { close(fd) }
    var first = stat()
    var fs = statfs()
    guard fstat(fd, &first) == 0, first.st_mode & S_IFMT == S_IFREG,
      first.st_dev != device, first.st_size >= 0,
      fstatfs(fd, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0
    else { throw invalid }
    if let bytes, first.st_size != bytes { throw mismatch(selected ?? "") }
    if bytes == nil, first.st_size > 64 << 20 {
      throw Failure(L("A lista SHA-256 excede 64 MiB."), 412)
    }
    var remaining = first.st_size
    let buffer = UnsafeMutableRawBufferPointer.allocate(
      byteCount: min(1 << 20, max(1, Int(remaining))), alignment: 64)
    defer { buffer.deallocate() }
    while remaining > 0 {
      try Task.checkCancellation()
      let n = Darwin.read(fd, buffer.baseAddress, min(buffer.count, Int(remaining)))
      if n < 0 && errno == EINTR { continue }
      guard n > 0 else { throw invalid }
      try consume(UnsafeRawBufferPointer(rebasing: buffer[..<n]))
      remaining -= Int64(n)
    }
    try Task.checkCancellation()
    var end = stat()
    guard fstat(fd, &end) == 0, Identity(first) == Identity(end),
      lstat(url.path, &end) == 0, Identity(first) == Identity(end)
    else {
      throw Failure(L("A referência mudou durante a leitura. Confira o original."), 412)
    }
  }

  package static func validChecksum(_ input: String) -> Bool {
    (try? hash(input.trimmingCharacters(in: .whitespacesAndNewlines))) != nil
  }

  /// A slash followed by a combining mark can be a single Swift Character.
  /// Check path boundaries as the file system sees them.
  static func validPath(_ path: String) -> Bool {
    guard !path.isEmpty, path.utf8.count <= 4096, !path.utf8.contains(92) else { return false }
    let components = path.utf8.split(separator: 47, omittingEmptySubsequences: false)
    return components.count <= 128
      && components.allSatisfy {
        validComponent(String(decoding: $0, as: UTF8.self))
      }
  }

  static func hash(_ text: String) throws -> Data {
    func nibble(_ value: UInt8) throws -> UInt8 {
      switch value {
      case 48...57: value - 48
      case 65...70: value - 55
      case 97...102: value - 87
      default: throw invalidDigest
      }
    }
    guard text.utf8.count == 64 else { throw invalidDigest }
    var bytes = Data()
    bytes.reserveCapacity(32)
    var it = text.utf8.makeIterator()
    while let a = it.next(), let b = it.next() {
      bytes.append(try (nibble(a) << 4) | nibble(b))
    }
    return bytes
  }

  struct Manifest {
    var pending = [UInt8]()
    let paths: Set<String>
    private(set) var matched = [String: Data]()
    private var first = true
    init(paths: Set<String>) { self.paths = paths }

    mutating func feed(_ bytes: UnsafeRawBufferPointer) throws {
      var start = 0
      while start < bytes.count {
        try Task.checkCancellation()
        let end = bytes[start...].firstIndex(of: 10) ?? bytes.count
        guard pending.count + end - start <= 4200 else { throw invalidManifest }
        pending.append(contentsOf: bytes[start..<end])
        if end < bytes.count {
          if pending.last == 13 { pending.removeLast() }
          try line()
        }
        start = end + 1
      }
    }
    private mutating func line() throws {
      if first, pending.starts(with: [0xef, 0xbb, 0xbf]) { pending.removeFirst(3) }
      first = false
      guard !pending.isEmpty else { return }
      guard pending.count > 66, pending[64] == 32, pending[65] == 32 || pending[65] == 42,
        let hex = String(validating: pending[..<64], as: UTF8.self),
        let hash = try? EditSession.ReviewReference.hash(hex),
        var path = String(validating: pending[66...], as: UTF8.self)
      else { throw invalidManifest }
      if path.hasPrefix("./") { path.removeFirst(2) }
      guard EditSession.ReviewReference.validPath(path)
      else { throw invalidManifest }
      if paths.contains(path) {
        guard matched.updateValue(hash, forKey: path) == nil else { throw invalidManifest }
      }
      pending.removeAll(keepingCapacity: true)
    }
    mutating func finish() throws -> [String: Data] {
      try line()
      if let path = paths.first(where: { matched[$0] == nil }) {
        throw Failure(L("A lista SHA-256 não inclui o arquivo.") + " " + path, 412)
      }
      return matched
    }
  }

  func digests(for changes: [EditSession.Change], excluding device: dev_t) throws -> [String: Data]
  {
    try Task.checkCancellation()
    guard let first = changes.first else { throw Self.invalid }
    switch self {
    case .checksum(let text):
      guard changes.count == 1 else { throw Failure(L("Selecione um arquivo.")) }
      return [first.path: try Self.hash(text.trimmingCharacters(in: .whitespacesAndNewlines))]
    case .manifest(let url):
      var parser = Manifest(paths: Set(changes.map(\.path)))
      try Self.read(Self.localPath(url, folder: false), excluding: device) { try parser.feed($0) }
      return try parser.finish()
    case .file(let url), .folder(let url):
      let folder: Bool
      if case .folder = self { folder = true } else { folder = false }
      guard folder || changes.count == 1 else { throw Failure(L("Selecione um arquivo.")) }
      let base = try Self.localPath(url, folder: folder)
      var result = [String: Data]()
      for change in changes {
        guard Self.validPath(change.path)
        else {
          throw Self.invalid
        }
        let source = folder ? base.appendingPathComponent(change.path, isDirectory: false) : base
        var hash = SHA256()
        try Self.read(source, excluding: device, bytes: change.bytes, selected: change.path) {
          hash.update(bufferPointer: $0)
        }
        result[change.path] = Data(hash.finalize())
      }
      return result
    }
  }
}
