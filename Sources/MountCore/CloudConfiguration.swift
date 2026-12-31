import Foundation
import Security
import Synchronization

/// One private rclone configuration for one interactive consent. rclone
/// refreshes its credentials by replacing the encrypted file. Its key lives
/// only in memory until Account.save commits it to the Mac's Keychain.
final class CloudConfiguration: Codable, Sendable, CustomStringConvertible,
  CustomDebugStringConvertible
{
  enum CodingKeys: CodingKey { case id, key, folder, volume, accepted }
  private let id: UUID
  private let key: Data
  private let folder: CopyNode
  private let volume: UUID?
  private let accepted: Mutex<CopyStamp?>
  private let base: URL
  private let committed: Mutex<Bool>
  var description: String { "CloudConfiguration" }
  var debugDescription: String { description }

  static let root = URL.applicationSupportDirectory.appending(
    path: "Mountly/Cloud.noindex", directoryHint: .isDirectory)
  static var invalid: Failure {
    Failure(L("Não foi possível conferir a configuração privada da conta. Entre novamente."))
  }
  private static let filename = "account.conf"
  private static let prefix = Data(
    "# Encrypted rclone configuration File\n\nRCLONE_ENCRYPT_V0:\n".utf8)
  private var directory: URL {
    base.appending(path: id.uuidString, directoryHint: .isDirectory)
  }
  var file: URL { directory.appending(path: Self.filename, directoryHint: .notDirectory) }

  init(from decoder: Decoder) throws {
    let record = try decoder.container(keyedBy: CodingKeys.self)
    id = try record.decode(UUID.self, forKey: .id)
    key = try record.decode(Data.self, forKey: .key)
    folder = try record.decode(CopyNode.self, forKey: .folder)
    volume = try record.decodeIfPresent(UUID.self, forKey: .volume)
    let stamp = try record.decode(CopyStamp.self, forKey: .accepted)
    accepted = Mutex(stamp)
    base = Self.root
    committed = Mutex(true)
    guard key.count == 32 else { throw Self.invalid }
  }

  func encode(to encoder: Encoder) throws {
    guard let stamp = accepted.withLock({ $0 }) else { throw Self.invalid }
    var record = encoder.container(keyedBy: CodingKeys.self)
    try record.encode(id, forKey: .id)
    try record.encode(key, forKey: .key)
    try record.encode(folder, forKey: .folder)
    try record.encodeIfPresent(volume, forKey: .volume)
    try record.encode(stamp, forKey: .accepted)
  }

  /// A private parent must not be a symlink, even when file permissions
  /// would otherwise allow the call. No re-creation while reopening.
  private static func check(_ url: URL, create: Bool, outer: Bool = false) throws -> CopyNode {
    var info = stat()
    if create {
      guard mkdir(url.path, 0o700) == 0 || errno == EEXIST else { throw invalid }
    }
    guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
      info.st_mode & (outer ? 0o022 : 0o077) == 0
    else { throw invalid }
    return CopyNode(info)
  }

  init(base: URL = root) throws {
    var random = Data(count: 32)
    guard
      random.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) })
        == errSecSuccess
    else { throw Self.invalid }
    key = random
    id = UUID()
    self.base = base
    committed = Mutex(false)
    _ = try Self.check(base.deletingLastPathComponent(), create: true, outer: true)
    _ = try Self.check(base, create: true)
    let path = base.appending(path: id.uuidString, directoryHint: .isDirectory)
    guard mkdir(path.path, 0o700) == 0 else { throw Self.invalid }
    folder = try Self.check(path, create: false)
    volume = CopyVolume(at: path, device: folder.device).uuid
    accepted = Mutex(nil)
    let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw Self.invalid }
    defer { close(fd) }
    let stamp = try CopyStamp(fd)
    accepted.withLock { $0 = stamp }
  }

  private func matchesFolder(_ current: CopyNode) -> Bool {
    if current.device == folder.device { return current == folder }
    guard let volume else { return false }
    return CopyVolume(at: directory, device: current.device).matches(
      folder, volume: volume, current: current)
  }

  private func openFolder() throws -> Int32 {
    _ = try Self.check(base.deletingLastPathComponent(), create: false, outer: true)
    _ = try Self.check(base, create: false)
    let current = try Self.check(directory, create: false)
    guard matchesFolder(current) else { throw Self.invalid }
    let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw Self.invalid }
    var actual = stat()
    guard fstat(fd, &actual) == 0, CopyNode(actual) == current else {
      close(fd)
      throw Self.invalid
    }
    return fd
  }

  private func checkFile(in dir: Int32, initial: Bool = false) throws -> CopyStamp {
    let fd = openat(dir, Self.filename, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw Self.invalid }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
      info.st_nlink == 1, info.st_mode & 0o077 == 0
    else { throw Self.invalid }
    if initial {
      guard info.st_size == 0 else { throw Self.invalid }
      return try CopyStamp(info)
    }
    guard info.st_size > Self.prefix.count, info.st_size <= 1 << 20 else { throw Self.invalid }
    var bytes = Data(count: Self.prefix.count)
    let count = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
    guard count == bytes.count, bytes == Self.prefix else { throw Self.invalid }
    return try CopyStamp(info)
  }

  private func current() throws -> CopyStamp {
    let dir = try openFolder()
    defer { close(dir) }
    return try checkFile(in: dir)
  }

  func validate() throws {
    guard try current() == accepted.withLock({ $0 }) else { throw Self.invalid }
  }

  /// rclone may replace its file to refresh access. Only adopt a new inode
  /// if the *same* key opens it and the file survives that check unchanged.
  private func recognize(
    with binary: URL, cancellable: Bool, session: Storage.ReadSession? = nil
  ) throws {
    try session?.check()
    let before = try current()
    if accepted.withLock({ $0 == before }) { return }
    _ = try invoke(
      binary, ["config", "encryption", "check"], limit: 1024, timeout: 8,
      cancellable: cancellable, session: session)
    guard try current() == before else { throw Self.invalid }
    accepted.withLock { $0 = before }
  }

  func initialize(with binary: URL) throws {
    let dir = try openFolder()
    defer { close(dir) }
    guard try checkFile(in: dir, initial: true) == accepted.withLock({ $0 }) else {
      throw Self.invalid
    }
    _ = try perform(
      binary, ["config", "encryption", "set"], limit: 1024, timeout: 8, cancellable: true)
  }

  private func invoke(
    _ binary: URL, _ args: [String], limit: Int, timeout: Int, pipe: ReadPipe? = nil,
    cancellable: Bool, loginLibrary: SharePointID? = nil, files: Helper.WorkingFiles? = nil,
    session: Storage.ReadSession? = nil
  ) throws -> Data {
    var environment = ["HOME": directory.path]
    // Set only the default for the "driveid" prompt on this one invocation.
    // Identity verification reads the resulting file without that override.
    if let loginLibrary { environment["RCLONE_ONEDRIVE_DRIVE_ID"] = loginLibrary.value }
    let options = ["--config", file.path, "--password-command", "/bin/cat", "--ask-password=false"]
    return try Helper.run(
      binary, options + args, env: environment, limit: limit, timeout: timeout,
      pipe: pipe,
      cancellable: cancellable, standardInput: Data((key.base64EncodedString() + "\n").utf8),
      files: files, session: session)
  }

  func run(
    _ binary: URL, _ args: [String], limit: Int, timeout: Int = 90, pipe: ReadPipe? = nil,
    cancellable: Bool = false, loginLibrary: SharePointID? = nil, session: Storage.ReadSession? = nil
  ) throws -> Data {
    try recognize(with: binary, cancellable: cancellable, session: session)
    return try perform(
      binary, args, limit: limit, timeout: timeout, pipe: pipe, cancellable: cancellable,
      loginLibrary: loginLibrary, session: session)
  }

  private func perform(
    _ binary: URL, _ args: [String], limit: Int, timeout: Int, pipe: ReadPipe? = nil,
    cancellable: Bool, loginLibrary: SharePointID? = nil, session: Storage.ReadSession? = nil
  ) throws -> Data {
    do {
      let data = try invoke(
        binary, args, limit: limit, timeout: timeout, pipe: pipe, cancellable: cancellable,
        loginLibrary: loginLibrary, session: session)
      try recognize(with: binary, cancellable: cancellable, session: session)
      return data
    } catch {
      // rclone can replace its file just before a cancel or a lost reply.
      // Verify ownership locally before retiring that temporary file. Do
      // not repeat the original command or adopt someone else's file.
      if !committed.withLock({ $0 }) { try? recognize(with: binary, cancellable: false) }
      throw error
    }
  }

  /// One atomic write into a new pipe (at most 512 bytes). The
  /// subcommand reads exactly the configuration key. rclone itself
  /// reads the remaining dialog or receipt, never a plaintext file.
  private func vaultInput(
    _ tool: URL, _ args: [String], data: Data, limit: Int, timeout: Int,
    files: Helper.WorkingFiles? = nil
  ) throws -> Data {
    let envelope = Data(key.base64EncodedString().utf8)
    let options = [
      "--config", file.path, "--password-command",
      "/bin/dd bs=\(envelope.count) count=1", "--ask-password=false",
    ]
    return try Helper.run(
      tool, options + args, env: ["HOME": directory.path], limit: limit,
      timeout: timeout, cancellable: true, standardInput: envelope + data, files: files)
  }

  /// A throwaway, encrypted local configuration. The dialog contains
  /// only fixed options and two copies of the validated single-line
  /// password. No user path enters this protocol. A single read of
  /// exactly the envelope key leaves the dialog on the same pipe.
  func installLocalVault(_ tool: URL, password: String) throws {
    try LocalVault.validate(password: password)
    try initialize(with: tool)
    let before = try current()
    guard accepted.withLock({ $0 }) == before, !committed.withLock({ $0 }) else {
      throw Self.invalid
    }
    let input = Data(
      "n\nvault\ncrypt\n.\nstandard\ntrue\ny\n\(password)\n\(password)\nn\nn\ny\nq\n".utf8)
    do {
      _ = try vaultInput(tool, ["config"], data: input, limit: 64 << 10, timeout: 15)
      try recognize(with: tool, cancellable: true)
    } catch {
      try? recognize(with: tool, cancellable: false)
      throw error
    }
    let review = try run(
      tool, ["config", "redacted", "vault"], limit: 4096, timeout: 8, cancellable: true)
    guard LocalVault.isLocalConfiguration(review) else { throw Self.invalid }
  }

  /// Unlike an authenticated cloud account, a vault has no refresh.
  /// Never adopt an externally replaced configuration between commands.
  func runLocalVault(
    _ tool: URL, _ args: [String], files: Helper.WorkingFiles, limit: Int = 4096,
    receipt: Data? = nil
  ) throws -> Data {
    let stamp = try current()
    guard !committed.withLock({ $0 }), accepted.withLock({ $0 }) == stamp else {
      throw Self.invalid
    }
    let output: Data
    if let receipt {
      // The password command consumes just the envelope. Only the tiny
      // checksum line goes into rcat, with no plaintext file on disk.
      guard receipt.count <= 210, files.input == nil, files.output == nil else { throw Self.invalid }
      output = try vaultInput(
        tool, args, data: receipt, limit: limit, timeout: 60, files: files)
    } else {
      output = try invoke(
        tool, args, limit: limit, timeout: 3600, cancellable: true, files: files)
    }
    guard try current() == stamp else { throw Self.invalid }
    return output
  }

  func matches(_ other: CloudConfiguration) -> Bool { id == other.id && folder == other.folder }

  func validateForSave() throws {
    if committed.withLock({ $0 }) {
      // A committed file can have been refreshed by an earlier session.
      // It must still be private. No new key or file is adopted here.
      _ = try current()
    } else {
      try validate()
    }
  }

  func didSave() { committed.withLock { $0 = true } }

  private static let cleanup = DispatchQueue(label: "Mountly.cloud.retire", qos: .utility)

  /// Only called after the account was removed from the Keychain or a new
  /// private login replaced it. Another process may have refreshed rclone's
  /// file since the last save. Never adopt that replacement just to remove
  /// it. Prove the key, the single remote and the exact file off MainActor.
  @discardableResult
  func retire(
    remote: String, type: String,
    locating binary: @escaping @Sendable () throws -> URL
  ) -> Task<Void, Never>? {
    guard committed.withLock({ $0 }), let candidate = try? current() else { return nil }
    if accepted.withLock({ $0 == candidate }) {
      discard(matching: candidate)
      return nil
    }
    return Task(priority: .utility) { [self] in
      try? await RecoveryIO.readCopy(on: Self.cleanup) { [self] in
        let tool = try binary()
        guard try current() == candidate else { return }
        // The mandatory encrypted header was checked by current(). Decrypt
        // with this login's random key, using a local metadata command only.
        let list = try invoke(
          tool, ["listremotes", "--json"], limit: 4096, timeout: 8, cancellable: true)
        guard CloudRemotes.containsOnly(remote, type: type, in: list),
          try current() == candidate
        else { return }
        try Task.checkCancellation()
        discard(matching: candidate)
      }
    }
  }

  /// Never recursively delete a directory, nor follow an unexpected link,
  /// even when canceling an unfinished login.
  func discard() {
    discard(matching: accepted.withLock { $0 })
  }

  private func discard(matching expected: CopyStamp?) {
    guard let dir = try? openFolder() else { return }
    defer { close(dir) }
    if let expected {
      try? expected.remove(Self.filename, in: dir)
    }
    if let current = try? Self.check(directory, create: false), matchesFolder(current) {
      _ = rmdir(directory.path)
    }
  }

  deinit {
    if !committed.withLock({ $0 }) { discard() }
  }
}
