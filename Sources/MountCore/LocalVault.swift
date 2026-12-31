import Foundation

/// An independent crypt configuration for one local operation. Never
/// accepts an arbitrary backend, a cloud account or an existing remote.
package struct LocalVault: Sendable {
  package enum Phase: Sendable {
    case preparing, reading, encrypting, restoring, checking, publishing
  }
  let tool: URL
  let configuration: CloudConfiguration

  static var invalid: Failure {
    Failure(L("Não foi possível conferir o cofre local. O arquivo de origem foi preservado."), 412)
  }

  package static func validate(password: String) throws {
    guard password.count >= 12, password.utf8.count <= 180,
      password.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
      !password.hasPrefix(" "), !password.hasSuffix(" "),
      password.utf8.elementsEqual(password.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
    else {
      throw Failure(
        L(
          "Use pelo menos 12 caracteres e até 180 bytes, sem quebras de linha ou espaços nas pontas."
        ))
    }
  }

  static func isLocalConfiguration(_ review: Data) -> Bool {
    guard let text = String(data: review, encoding: .utf8) else { return false }
    // Validate the generated local-only profile before using any paths.
    // Reject a changed dialog, extra settings, sections or unredacted data.
    var expected: Set<String> = ["[vault]", "type = crypt", "remote = .", "password = XXX"]
    for line in text.split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
      guard expected.remove(String(line)) != nil else { return false }
    }
    return expected.isEmpty
  }

  init(password: String, binary: URL? = nil, base: URL = CloudConfiguration.root) throws {
    try Self.validate(password: password)
    try Task.checkCancellation()
    tool = try binary ?? Helper.installed("rclone")
    configuration = try CloudConfiguration(base: base)
    try configuration.installLocalVault(tool, password: password)
  }

  // These are local operations only. Keep the client small and serial,
  // avoid persistent caches and fail closed on bad encrypted names.
  static let options = ["--crypt-strict-names"] + readOptions

  // rclone cat lists the directory even with an exact file name. On
  // restore only, the checked directory may also have a .DS_Store.
  // Check membership ourselves before and after each exact read.
  static let readOptions = [
    "--crypt-pass-bad-blocks=false", "--crypt-no-data-encryption=false",
    "--crypt-filename-encryption", "standard", "--crypt-directory-name-encryption",
    "--retries", "1", "--low-level-retries", "1", "--buffer-size", "128K",
    "--transfers", "1", "--checkers", "1", "--multi-thread-streams", "0",
  ]

  func invoke(_ arguments: [String], in directory: FileHandle, source: FileHandle? = nil) throws
    -> Data
  {
    try configuration.runLocalVault(
      tool, Self.options + arguments, files: .init(directory: directory, input: source))
  }

  static let work = UUID()
  static let privateFiles = URL.applicationSupportDirectory.appending(
    path: "Mountly/Vaults.noindex", directoryHint: .isDirectory)

  package struct Source: Sendable {
    let retained: EditSession.RetainedCopy
    package let name: String
    package let bytes: Int64
  }

  @concurrent package static func select(_ url: URL) async throws -> Source {
    let folder = try await LocalCopyFolder.inspect(url.deletingLastPathComponent())
    let input = try await EditSession.RetainedCopy.select(url, in: folder)
    return try await RecoveryIO.readCopy(on: RecoveryIO.files) {
      try input.validate()
      let name = url.lastPathComponent.precomposedStringWithCanonicalMapping
      try VaultReceipt.check(name)
      guard input.bytes >= 0 else { throw invalid }
      try VaultInventory.checkDocument(url, folder: false)
      let metadata = try MacMetadata.inspect(url)
      guard !metadata.contains(.resourceFork) else {
        throw Failure(
          L("Este arquivo contém recursos do Mac. Comprima-o no Finder e selecione o arquivo ZIP."))
      }
      try input.validate()
      return Source(retained: input, name: name, bytes: input.bytes)
    }
  }

  package struct Incomplete: LocalizedError, Sendable {
    package let folder: URL
    package var errorDescription: String? {
      L(
        "O original foi preservado. A pasta temporária pode conter arquivos sem criptografia. Revise o conteúdo no Finder antes de removê-la."
      )
    }
  }

  typealias Report = @Sendable (Phase) -> Void

  /// Allow 0.1% for framing plus one MiB for the receipt, file system
  /// metadata and block rounding. The shared free-space margin is separate.
  static func estimatedStorage(for bytes: Int64) throws -> Int64 {
    guard bytes >= 0 else { throw StagingSpace.full }
    let (total, overflow) = bytes.addingReportingOverflow(bytes / 1000 + (1 << 20))
    guard !overflow else { throw StagingSpace.full }
    return total
  }

  func seal(_ source: Source, to target: URL, in parent: LocalCopyFolder, progress: Report) throws {
    try Task.checkCancellation()
    try parent.requireOutside(Self.privateFiles.deletingLastPathComponent())
    let input = source.retained
    try input.validate()
    try parent.requireParent(of: target)
    try parent.directory.requireFree(target.lastPathComponent)
    let grant = try StagingSpace.holdDirectory(
      parent.handle.fileDescriptor, bytes: Self.estimatedStorage(for: source.bytes))
    defer { withExtendedLifetime(grant) {} }
    progress(.reading)
    let before = try EditSession.InspectedFile(input.url, retained: input)
    guard before.bytes == source.bytes else { throw Self.invalid }
    let receipt = try VaultReceipt(name: source.name, digest: before.digest)
    let stage = try VaultWorkspace(target, parent: parent)
    var written = VaultWorkspace.Output()
    do {
      try populate(
        stage, from: source, before: before, receipt: receipt, written: &written, progress: progress
      )
    } catch {
      if let location = stage.remainingAfterFailure(written) { throw Incomplete(folder: location) }
      throw error
    }
  }

  private func populate(
    _ stage: VaultWorkspace, from source: Source, before: EditSession.InspectedFile,
    receipt: VaultReceipt, written: inout VaultWorkspace.Output, progress: Report
  ) throws {
    let input = source.retained
    progress(.encrypting)
    try input.validate()
    try stage.check()
    let onlyNew = ["--immutable", "--ignore-existing", "--no-traverse"]
    let reader = try input.independentReader()
    let origin = try VaultOrigin(reader.fileDescriptor)
    _ = try invoke(
      onlyNew + ["copyto", "/dev/fd/3", "vault:" + source.name],
      in: stage.folder, source: reader)
    let dataFile = try stage.output(count: 1)
    guard let first = dataFile.first, first.value.modified.bytes > source.bytes else {
      throw Self.invalid
    }
    try input.validate()
    let line = receipt.bytes
    _ = try configuration.runLocalVault(
      tool,
      Self.options + onlyNew
        + ["rcat", "--size", String(line.count), "vault:" + VaultReceipt.filename],
      files: .init(directory: stage.folder), receipt: line)
    let output = try stage.output(count: 2)
    guard output[first.key] == first.value else { throw Self.invalid }
    progress(.checking)
    try receipt.verify(invoke(["hashsum", "SHA-256", "--download", "vault:"], in: stage.folder))
    // Claim only the two objects we actually verified. Unknown partials
    // are never eligible for deletion during error cleanup.
    guard try stage.output(count: 2) == output else { throw Self.invalid }
    written = output
    let fd = openat(
      stage.folder.fileDescriptor, first.key,
      O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw Self.invalid }
    defer { close(fd) }
    guard try CopyStamp(fd) == first.value else { throw Self.invalid }
    try origin.preserve(on: fd)
    let final = try CopyStamp(fd)
    guard final.node == first.value.node, final.modified == first.value.modified else {
      throw Self.invalid
    }
    written[first.key] = final
    try StagingSpace.check(stage.folder.fileDescriptor)
    progress(.publishing)
    try stage.publish(written) {
      try before.recheck(input.url)
      try input.validate()
      guard try VaultOrigin(reader.fileDescriptor) == origin else { throw Self.invalid }
    }
  }

  package static func create(
    _ source: Source, password: String, to target: URL, in parent: LocalCopyFolder,
    progress: @escaping @Sendable (Phase) -> Void
  ) async throws {
    try await RecoveryIO.perform(for: work) {
      progress(.preparing)
      try source.retained.validate()
      try parent.requireParent(of: target)
      try parent.directory.requireFree(target.lastPathComponent)
      let vault = try Self(password: password, base: privateFiles)
      try vault.seal(source, to: target, in: parent, progress: progress)
    }
  }
}
