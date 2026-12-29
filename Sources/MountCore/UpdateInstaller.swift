import CryptoKit
import Foundation
import MachO

/// Updates are prepared off the main thread. The old bundle never leaves
/// its filesystem. Exchanging directories is the only visible change.
package final class UpdateInstaller: @unchecked Sendable {
  struct Identity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    init(_ url: URL) throws {
      var s = stat()
      guard lstat(url.path, &s) == 0, s.st_uid == geteuid(),
        s.st_mode & S_IFMT == S_IFDIR
      else { throw ReleaseCatalog.invalid }
      device = s.st_dev
      inode = s.st_ino
    }
  }
  private struct Manifest: Equatable, Sendable {
    let version: ReleaseVersion
    let channel: String
    let build: UInt64
    let tree: Data
  }
  private let root: URL, target: URL, staged: URL
  private let workspace: Identity, previous: Identity, incoming: Identity
  private let old: Manifest, next: Manifest
  private let lock = NSLock()
  private var closed = false

  private static func checkTool(_ executable: String, _ arguments: [String]) throws {
    let task = Process()
    task.executableURL = URL(filePath: executable)
    task.arguments = arguments
    task.standardInput = FileHandle.nullDevice
    task.standardOutput = FileHandle.nullDevice
    task.standardError = FileHandle.nullDevice
    try task.run()
    task.waitUntilExit()
    guard task.terminationReason == .exit, task.terminationStatus == 0 else {
      throw ReleaseCatalog.invalid
    }
  }

  /// Pin the entire staged tree, including file modes and unsealed files.
  /// A later, valid but unrelated ad-hoc signature is not the reviewed app.
  private static func tree(_ root: URL) throws -> Data {
    var info = stat()
    guard lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
      throw ReleaseCatalog.invalid
    }
    var pending = [""]
    var count = 0
    var bytes: Int64 = 0
    var hash = SHA256()
    while let relative = pending.popLast() {
      try Task.checkCancellation()
      let child = relative.isEmpty ? root : root.appendingPathComponent(relative)
      var s = stat()
      guard lstat(child.path, &s) == 0, s.st_dev == info.st_dev,
        (s.st_mode & 0o6000) == 0,
        s.st_mode & S_IFMT == S_IFDIR || (s.st_mode & S_IFMT == S_IFREG && s.st_nlink == 1)
      else { throw ReleaseCatalog.invalid }
      hash.update(data: Data(relative.utf8))
      hash.update(data: Data([0]))
      withUnsafeBytes(of: s.st_mode.bigEndian) { hash.update(bufferPointer: $0) }
      if s.st_mode & S_IFMT == S_IFDIR {
        let names = try FileManager.default.contentsOfDirectory(atPath: child.path)
        count += names.count
        guard count <= 16_384 else { throw ReleaseCatalog.invalid }
        for name in names.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
          pending.append(relative.isEmpty ? name : relative + "/" + name)
        }
      } else {
        guard s.st_size >= 0, s.st_size <= (512 << 20) - bytes else { throw ReleaseCatalog.invalid }
        bytes += s.st_size
        hash.update(data: try fileDigest(child))
      }
    }
    return Data(hash.finalize())
  }

  private static func manifest(_ url: URL) throws -> Manifest {
    let fingerprint = try tree(url)
    let info = url.appendingPathComponent("Contents/Info.plist")
    let exe = url.appendingPathComponent("Contents/MacOS/Mountly")
    guard let length = try info.resourceValues(forKeys: [.fileSizeKey]).fileSize,
      length > 0, length < 1 << 20,
      let fields = try PropertyListSerialization.propertyList(
        from: Data(contentsOf: info), format: nil) as? [String: Any],
      fields["CFBundleIdentifier"] as? String == "io.github.thiagomiranda3.Mountly",
      fields["CFBundleExecutable"] as? String == "Mountly",
      fields["CFBundlePackageType"] as? String == "APPL",
      fields["LSUIElement"] as? Bool == true,
      fields["MountlyChannel"] == nil || fields["MountlyChannel"] is String,
      let label = fields["CFBundleShortVersionString"] as? String,
      let version = ReleaseVersion(label), let number = fields["CFBundleVersion"] as? String,
      let build = UInt64(number), String(build) == number,
      let minimum = fields["LSMinimumSystemVersion"] as? String,
      FileManager.default.isExecutableFile(atPath: exe.path)
    else { throw ReleaseCatalog.invalid }
    let parts = minimum.split(separator: ".", omittingEmptySubsequences: false)
    let numbers = parts.compactMap { Int($0) }
    guard numbers.count == parts.count, (1...3).contains(parts.count),
      numbers.allSatisfy({ $0 >= 0 })
    else { throw ReleaseCatalog.invalid }
    let required = OperatingSystemVersion(
      majorVersion: numbers[0],
      minorVersion: numbers.count >= 2 ? numbers[1] : 0,
      patchVersion: numbers.count == 3 ? numbers[2] : 0)
    guard ProcessInfo.processInfo.isOperatingSystemAtLeast(required) else {
      throw Failure(L("A atualização requer uma versão mais recente do macOS."))
    }
    try checkTool("/usr/bin/codesign", ["--verify", "--strict", "--deep", url.path])
    // CoreFoundation reads the Mach-O header directly. Invoking lipo can
    // prompt a Mac without developer tools to install them.
    let architectures = CFBundleCopyExecutableArchitecturesForURL(exe as CFURL) as? [Int32]
    #if arch(arm64)
      guard architectures?.contains(CPU_TYPE_ARM64) == true else { throw ReleaseCatalog.invalid }
    #elseif arch(x86_64)
      guard architectures?.contains(CPU_TYPE_X86_64) == true else { throw ReleaseCatalog.invalid }
    #else
      throw ReleaseCatalog.invalid
    #endif
    return Manifest(
      version: version, channel: fields["MountlyChannel"] as? String ?? "",
      build: build, tree: fingerprint)
  }

  private init(root: URL, target: URL, package: ReleaseCatalog.Package) throws {
    self.root = root
    self.target = target
    staged = root.appendingPathComponent("Candidate")
    workspace = try Identity(root)
    previous = try Identity(target)
    incoming = try Identity(staged)
    old = try Self.manifest(target)
    next = try Self.manifest(staged)
    guard previous.device == incoming.device, previous != incoming,
      next.version == package.version, next.channel.isEmpty, next.build > old.build,
      next.version.newer(than: old.version.description, channel: old.channel)
    else { throw ReleaseCatalog.invalid }
  }

  static func workspace(for target: URL) throws -> URL {
    guard target.lastPathComponent == "Mountly.app" else { throw ReleaseCatalog.invalid }
    let parent = target.deletingLastPathComponent()
    _ = try Identity(parent)
    let directory = parent.appendingPathComponent(".mountly-" + UUID().uuidString + ".noindex")
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    return directory
  }

  package static func personalInstallation(_ target: URL) -> Bool {
    let home = FileManager.default.homeDirectoryForCurrentUser
    let expected = home.appendingPathComponent("Applications/Mountly.app")
    return target.standardizedFileURL.path == expected.standardizedFileURL.path
      && target.resolvingSymlinksInPath().path == expected.standardizedFileURL.path
  }

  @concurrent package static func prepare(_ package: ReleaseCatalog.Package, target: URL)
    async throws -> UpdateInstaller
  {
    guard personalInstallation(target) else { throw ReleaseCatalog.invalid }
    let root = try workspace(for: target)
    let image = root.appendingPathComponent("Update.dmg")
    do { try await ReleaseCatalog.download(package, to: image) } catch {
      try? FileManager.default.removeItem(at: root)
      throw error
    }
    return try await stage(package, in: root, target: target)
  }

  /// This entry point also supports disposable signed test apps. The product
  /// only reaches it using the fixed GitHub endpoint and personal target.
  static func stage(_ package: ReleaseCatalog.Package, in root: URL, target: URL) async throws
    -> UpdateInstaller
  {
    let fm = FileManager.default
    let image = root.appendingPathComponent("Update.dmg")
    let point = root.appendingPathComponent("Read")
    let owner = try Identity(root)
    var keep = false
    defer {
      // Refuse to remove anything recursively while an image is attached.
      var current = stat()
      let local =
        lstat(point.path, &current) == 0
        ? current.st_dev == owner.device && current.st_mode & S_IFMT == S_IFDIR
        : errno == ENOENT
      if !keep, local, (try? Identity(root)) == owner {
        try? fm.removeItem(at: root)
      }
    }
    try fm.createDirectory(
      at: point, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    try package.verify(image)
    try Task.checkCancellation()
    try await Mount.launch(
      "/usr/sbin/diskutil",
      [
        "image", "attach", "--readOnly", "--nobrowse", "--mountOptions", "noexec,nosuid,nodev",
        "--mountPoint", point.path, image.path,
      ])
    let source = point.appendingPathComponent("Mountly.app")
    var failure: Error?
    do {
      let props = try point.resourceValues(forKeys: [
        .volumeIsReadOnlyKey, .volumeURLKey, .volumeIsEjectableKey,
      ])
      guard props.volumeIsReadOnly == true, props.volumeIsEjectable == true,
        props.volume?.standardizedFileURL.path == point.standardizedFileURL.path
      else { throw ReleaseCatalog.invalid }
      let approved = try tree(source)
      let candidate = root.appendingPathComponent("Candidate")
      try fm.copyItem(at: source, to: candidate)
      guard try tree(candidate) == approved else { throw ReleaseCatalog.invalid }
    } catch { failure = error }
    // Do not eject an unrelated parent volume if the expected mount failed.
    var s = stat()
    var parent = stat()
    guard lstat(point.path, &s) == 0, lstat(root.path, &parent) == 0, s.st_dev != parent.st_dev,
      s.st_mode & S_IFMT == S_IFDIR
    else { throw ReleaseCatalog.invalid }
    try await Mount.launch("/usr/sbin/diskutil", ["eject", point.path])
    if let failure { throw failure }
    try package.verify(image)
    try fm.removeItem(at: image)
    let prepared = try UpdateInstaller(root: root, target: target, package: package)
    keep = true
    return prepared
  }

  private func clean() {
    guard !closed, (try? Identity(root)) == workspace, (try? Identity(staged)) == incoming else {
      return
    }
    closed = true
    try? FileManager.default.removeItem(at: root)
  }

  package func discard() { lock.withLock { clean() } }
  deinit { clean() }

  package func commit() throws { try exchange(verifySwap: {}) }

  func exchange(verifySwap: () throws -> Void) throws {
    try lock.withLock {
      guard !closed, try Identity(root) == workspace, try Identity(target) == previous,
        try Identity(staged) == incoming, try Self.manifest(staged) == next,
        try Self.manifest(target) == old
      else { throw ReleaseCatalog.invalid }
      guard renamex_np(staged.path, target.path, UInt32(RENAME_SWAP)) == 0 else {
        throw Failure(
          L("Não foi possível substituir o Mountly. A instalação anterior foi mantida."))
      }
      closed = true
      do {
        guard try Identity(target) == incoming, try Identity(staged) == previous,
          try Self.manifest(target) == next
        else { throw ReleaseCatalog.invalid }
        try verifySwap()
        try RecoverySync.directory(target.deletingLastPathComponent())
      } catch {
        guard (try? Identity(target)) == incoming, (try? Identity(staged)) == previous,
          renamex_np(staged.path, target.path, UInt32(RENAME_SWAP)) == 0
        else {
          throw Failure(L("Confira as duas versões do aplicativo em ") + root.path)
        }
        closed = false
        clean()
        throw error
      }
      try? FileManager.default.removeItem(at: root)
    }
  }
}

extension UpdateInstaller {
  /// A damaged or inaccessible journal is just as important as a normal
  /// pending upload. Never interpret a permission error as an empty folder.
  package static func journalsClear(_ root: URL) -> Bool {
    var entry = stat()
    guard lstat(root.path, &entry) == 0 else { return errno == ENOENT }
    guard entry.st_mode & S_IFMT == S_IFDIR,
      let folders = try? FileManager.default.contentsOfDirectory(
        at: root, includingPropertiesForKeys: nil)
    else { return false }
    for child in folders where child.lastPathComponent != ".DS_Store" {
      guard UUID(uuidString: child.lastPathComponent) != nil, lstat(child.path, &entry) == 0,
        entry.st_mode & S_IFMT == S_IFDIR,
        let contents = try? FileManager.default.contentsOfDirectory(atPath: child.path),
        contents.allSatisfy({ $0 == ".DS_Store" })
      else { return false }
    }
    return true
  }
}
