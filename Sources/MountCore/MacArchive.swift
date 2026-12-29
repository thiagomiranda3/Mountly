import AppleArchive
import Foundation
import System

/// A single ordinary Apple Archive. Native attributes travel with the data,
/// regardless of whether the server knows about resource forks or tags.
package final class MacArchive: Sendable {
  private static var invalid: Failure {
    Failure(L("Não foi possível preservar o arquivo e seus atributos no pacote do Mac."))
  }

  private struct Proof: Equatable {
    let size: Int64, modified: Int, modifiedFraction: Int, created: Int, createdFraction: Int
    let digest: Data, attributes: Data

    func matchesDataAndDates(_ other: Proof) -> Bool {
      size == other.size && modified == other.modified && modifiedFraction == other.modifiedFraction
        && created == other.created && createdFraction == other.createdFraction
        && digest == other.digest
    }

    /// A cross-volume copy can collapse independent creation/modification
    /// times into one timestamp, including two exFAT ticks 10 ms apart.
    /// Modify only the private copy, before encoding and full verification.
    func restoreDates(on snapshot: URL, distinctFrom source: URL) throws {
      let fd = Darwin.open(snapshot.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
      guard fd >= 0 else { throw MacArchive.invalid }
      defer { close(fd) }
      var file = stat()
      var original = stat()
      guard fstat(fd, &file) == 0, file.st_mode & S_IFMT == S_IFREG, file.st_nlink == 1,
        file.st_size == size, lstat(source.path, &original) == 0,
        original.st_mode & S_IFMT == S_IFREG,
        file.st_dev != original.st_dev || file.st_ino != original.st_ino
      else { throw MacArchive.invalid }
      guard file.st_birthtimespec.tv_sec != created
        || file.st_birthtimespec.tv_nsec != createdFraction
        || file.st_mtimespec.tv_sec != modified
        || file.st_mtimespec.tv_nsec != modifiedFraction
      else { return }
      var fields = attrlist()
      fields.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
      fields.commonattr = attrgroup_t(ATTR_CMN_CRTIME | ATTR_CMN_MODTIME)
      var dates = [
        timespec(tv_sec: created, tv_nsec: createdFraction),
        timespec(tv_sec: modified, tv_nsec: modifiedFraction),
      ]
      let ok = dates.withUnsafeMutableBytes { raw in
        fsetattrlist(fd, &fields, raw.baseAddress, raw.count, 0)
      }
      guard ok == 0 else { throw MacArchive.invalid }
    }

    init(_ file: URL) throws {
      var before = stat()
      var after = stat()
      guard lstat(file.path, &before) == 0, before.st_mode & S_IFMT == S_IFREG
      else { throw MacArchive.invalid }
      size = before.st_size
      modified = before.st_mtimespec.tv_sec
      modifiedFraction = before.st_mtimespec.tv_nsec
      created = before.st_birthtimespec.tv_sec
      createdFraction = before.st_birthtimespec.tv_nsec
      digest = try fileDigest(file)
      attributes = try MacMetadata.signature(file)
      guard lstat(file.path, &after) == 0,
        ShadowIntegrity.Identity(before) == ShadowIntegrity.Identity(after)
      else { throw MacArchive.invalid }
    }
  }

  private let folder: URL
  let file: URL
  let digest: Data
  package let size: Int64
  package let name: String

  private init(folder: URL, file: URL, digest: Data, size: Int64, name: String) {
    self.folder = folder
    self.file = file
    self.digest = digest
    self.size = size
    self.name = name
  }

  deinit { try? FileManager.default.removeItem(at: folder) }

  private static func encode(_ folder: URL, to target: URL) throws {
    guard let keys = ArchiveHeader.FieldKeySet("TYP,PAT,DAT,SIZ,CTM,MTM,XAT,SH2")
    else { throw invalid }
    let fd = Darwin.open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw invalid }
    defer { close(fd) }
    try ArchiveByteStream.withFileStream(fd: FileDescriptor(rawValue: fd), automaticClose: false) {
      file in
      try ArchiveByteStream.withCompressionStream(
        using: .lzfse, writingTo: file, blockSize: 256 << 10, threadCount: 1
      ) { compressor in
        try ArchiveStream.withEncodeStream(writingTo: compressor, threadCount: 1) { archive in
          try archive.writeDirectoryContents(
            archiveFrom: FilePath(folder.path), keySet: keys, threadCount: 1)
        }
      }
    }
    try RecoverySync.commit(fd)
  }

  /// Private verification only, on the file created in this same operation.
  /// Never feed the extractor bytes downloaded from a server.
  private static func checkRoundTrip(_ file: URL, to restored: URL) throws {
    let fd = Darwin.open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw invalid }
    defer { close(fd) }
    try ArchiveByteStream.withFileStream(fd: FileDescriptor(rawValue: fd), automaticClose: false) {
      file in
      try ArchiveByteStream.withDecompressionStream(readingFrom: file, threadCount: 1) { decoder in
        try ArchiveStream.withDecodeStream(readingFrom: decoder, threadCount: 1) { input in
          try ArchiveStream.withExtractStream(
            extractingTo: FilePath(restored.path), threadCount: 1
          ) { output in
            _ = try ArchiveStream.process(readingFrom: input, writingTo: output, threadCount: 1)
          }
        }
      }
    }
  }

  @concurrent package static func prepare(_ source: URL) async throws -> MacArchive {
    let fm = FileManager.default
    let name = source.lastPathComponent
    guard source.isFileURL, validComponent(name), !name.hasPrefix("._") else { throw invalid }
    let folder = fm.temporaryDirectory.appendingPathComponent("Mountly-" + UUID().uuidString)
    try fm.createDirectory(
      at: folder, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    var complete = false
    defer { if !complete { try? fm.removeItem(at: folder) } }
    let input = folder.appendingPathComponent("Input")
    let restored = folder.appendingPathComponent("Check")
    for dir in [input, restored] {
      try fm.createDirectory(
        at: dir, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    }
    let snapshot = input.appendingPathComponent(name)
    let archive = folder.appendingPathComponent("Transport.aar")
    let evidence = try Proof(source)
    let free = try folder.resourceValues(forKeys: [.volumeAvailableCapacityKey])
      .volumeAvailableCapacity
    let bytes = try MacMetadata.archiveBytes(source, payload: evidence.size)
    try EditSession.requireFreeSpace(
      free.map(Int64.init), incoming: bytes, backup: bytes)
    // The private directory contains exactly one regular file. Do not scan
    // the directory selected by the user or read its siblings.
    try fm.copyItem(at: source, to: snapshot)
    try evidence.restoreDates(on: snapshot, distinctFrom: source)
    let staged = try Proof(snapshot)
    guard staged.matchesDataAndDates(evidence) else { throw invalid }
    // The system can attach quarantine on the way from exFAT to APFS.
    // Keep it intact. The package must reproduce this staged proof exactly.
    if staged.attributes != evidence.attributes {
      try MacMetadata.verifyCopy(from: source, to: snapshot)
    }
    try encode(input, to: archive)
    try Task.checkCancellation()
    let digest = try fileDigest(archive)
    try fm.removeItem(at: input)
    try checkRoundTrip(archive, to: restored)
    let names = try fm.contentsOfDirectory(atPath: restored.path)
    guard names.count == 1, names[0].utf8.elementsEqual(name.utf8) else { throw invalid }
    let decoded = try Proof(restored.appendingPathComponent(name))
    let final = try Proof(source)
    guard decoded == staged, final == evidence, try fileDigest(archive) == digest
    else { throw invalid }
    try fm.removeItem(at: restored)
    var info = stat()
    guard lstat(archive.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0
    else { throw invalid }
    let suffix = "-" + UUID().uuidString + ".aar"
    var stem = name
    while (stem + suffix).utf8.count > 242 { stem.removeLast() }
    complete = true
    return MacArchive(
      folder: folder, file: archive, digest: digest, size: info.st_size,
      name: stem + suffix)
  }

  /// A new local name only. Verify the destination filesystem's copy, even
  /// if FileManager was able to use a clone instead of copying the bytes.
  @concurrent package func save(to destination: URL) async throws {
    guard destination.isFileURL, validComponent(destination.lastPathComponent) else {
      throw Self.invalid
    }
    let dir = destination.deletingLastPathComponent()
    let privateDir = dir.appendingPathComponent(".Mountly-" + UUID().uuidString + ".partial")
    try FileManager.default.createDirectory(
      at: privateDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let temporary = privateDir.appendingPathComponent("archive.tmp")
    defer {
      unlink(temporary.path)
      rmdir(privateDir.path)
    }
    try FileManager.default.copyItem(at: file, to: temporary)
    guard try fileDigest(temporary) == digest else { throw Self.invalid }
    let fd = Darwin.open(temporary.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else { throw Self.invalid }
    defer { close(fd) }
    try RecoverySync.commit(fd)
    try Task.checkCancellation()
    guard renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0
    else { throw Failure(L("Não foi possível publicar a cópia sem substituir o destino.")) }
  }

  func stage(_ journal: Journal) throws {
    let input = try FileHandle(forReadingFrom: file)
    defer { try? input.close() }
    let fd = Darwin.open(journal.file.path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw Self.invalid }
    let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? output.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
      info.st_size == 0
    else { throw Self.invalid }
    var remaining = size
    while remaining > 0 {
      try Task.checkCancellation()
      guard let data = try input.read(upToCount: Int(min(1 << 20, remaining))), !data.isEmpty
      else { throw Self.invalid }
      try output.write(contentsOf: data)
      remaining -= Int64(data.count)
    }
    guard (try input.read(upToCount: 1) ?? Data()).isEmpty else { throw Self.invalid }
    try output.close()
    guard try fileDigest(journal.file) == digest else { throw Self.invalid }
  }
}

extension Storage {
  /// Use the ordinary durable journal and create-only path. No metadata is
  /// attached to a separate remote object or to an existing Finder file.
  @discardableResult @concurrent package func sendArchive(
    _ archive: MacArchive, in folder: String, journals: URL = Journal.root,
    progress: (@Sendable (Int64) -> Void)? = nil
  ) async throws -> String {
    let path = folder.appendingRemote(archive.name)
    guard profile.canWrite, !profile.usesLocalDisk, !profile.kind.native, !profile.kind.cloud,
      profile.kind != .demo,
      try pathParts(path).joined(separator: "/").utf8.elementsEqual(path.utf8)
    else { throw Failure(L("Somente leitura."), 403) }
    let token = sessionGeneration
    let journal = try Journal(
      profile: profile, path: path, size: archive.size, version: "", base: journals)
    do {
      try archive.stage(journal)
      try Task.checkCancellation()
      try checkSession(token)
    } catch {
      // The upload has not started and the source is untouched.
      journal.files.removeIfUnchanged(payload: archive.digest)
      throw error
    }
    try journal.beginUpload(archive.digest)
    do {
      try await apply(
        .put(journal.file, nil), to: path, expected: archive.digest,
        session: token, journal: journal, progress: progress)
    } catch {
      try? journal.record((error as? Failure)?.status == 412 ? "conflict" : "unconfirmed")
      throw error
    }
    try journal.confirmed()
    return path
  }
}

extension EditSession {
  /// Bind the selected file before the potentially long archive operation
  /// and validate it again afterwards. This never marks an edit as sent.
  package func archive(_ change: Change) async throws -> MacArchive {
    guard let bound = try bindForReview([change]).first else { throw invalid }
    let result = try await MacArchive.prepare(file(change.path))
    _ = try bindForReview([bound])
    return result
  }
}
