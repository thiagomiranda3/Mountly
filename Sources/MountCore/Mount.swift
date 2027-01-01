import Foundation

package enum Mount {
  package struct CommandFailure: LocalizedError, Sendable {
    package let started: Bool
    let operation: String
    let code: Int32

    package var errorDescription: String? {
      let format: String
      if !started {
        format = L("O macOS não iniciou a ferramenta (%d).")
      } else if operation == "diskutil eject" || operation == "diskutil unmount" {
        format = L(
          "O macOS não confirmou a ejeção (%d). Se o volume continuar montado, aguarde o fim das cópias e feche os arquivos abertos antes de tentar de novo."
        )
      } else {
        format = L(
          "O macOS não confirmou o resultado (%d). Confira o estado do volume antes de repetir a operação."
        )
      }
      return operation + " · " + String(format: format, code)
    }
  }

  #if DEBUG
    @TaskLocal static var commandFault: (@Sendable (String, Bool) -> Int32?)?
  #endif

  @concurrent static func launch(
    _ path: String, _ args: [String], input: FileHandle = FileHandle.nullDevice,
    opening: Storage.ReadSession? = nil
  )
    async throws
  {
    // Never include subprocess arguments or stderr. An image URL contains
    // an ephemeral capability, and paths may include private file names.
    let operation: String
    switch args.first {
    case "image": operation = "diskutil image attach"
    case "eject": operation = "diskutil eject"
    case "unmount": operation = "diskutil unmount"
    default: operation = URL(fileURLWithPath: path).lastPathComponent
    }
    #if DEBUG
      if let code = commandFault?(operation, false) {
        throw CommandFailure(started: false, operation: operation, code: code)
      }
    #endif
    // After Process.run, attachment may have succeeded even when the
    // caller loses its session. From then on always reconcile ownership.
    try opening?.check()
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
      let p = Process()
      p.executableURL = URL(filePath: path)
      p.arguments = args
      p.standardInput = input
      p.standardOutput = FileHandle.nullDevice
      p.standardError = FileHandle.nullDevice
      p.terminationHandler = { process in
        if process.terminationReason == .exit && process.terminationStatus == 0 {
          c.resume()
        } else {
          c.resume(
            throwing: CommandFailure(
              started: true, operation: operation, code: process.terminationStatus))
        }
      }
      do {
        try p.run()
      } catch {
        c.resume(
          throwing: CommandFailure(
            started: false, operation: operation, code: Int32(clamping: (error as NSError).code)))
      }
    }
    #if DEBUG
      if let code = commandFault?(operation, true) {
        throw CommandFailure(started: true, operation: operation, code: code)
      }
    #endif
  }
  @concurrent package static func attach(
    _ bridge: Bridge,
    base: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Volumes"),
    session: UInt64? = nil
  ) async throws -> URL {
    try Task.checkCancellation()
    let opening = session.map { Storage.ReadSession(owner: bridge.storage, generation: $0) }
    try opening?.check()
    if bridge.isLocal { try DiskAttachments.requireService() }
    let p = bridge.storage.profile
    let fm = FileManager.default
    try fm.createDirectory(
      at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let point = base.appendingPathComponent(p.name, isDirectory: true)
    if let session = bridge.edits {
      try await session.reserveMount(point)
    } else {
      try fm.createDirectory(
        at: point, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    var attempted = false
    var reserved: Directory?
    do {
      let folder = try Directory(point)
      reserved = folder
      try Task.checkCancellation()
      try opening?.check()
      let url = try await bridge.start()
      let source = bridge.isLocal ? url.appendingPathComponent("Mountly.dmg") : url
      let claim = Attachment(
        directory: folder, source: source, shadow: bridge.edits?.shadow,
        fileSystem: bridge.image?.fileSystem ?? "exfat")
      bridge.attachment.withLock { $0 = claim }
      try Task.checkCancellation()
      if bridge.isLocal {
        var args = [
          "image", "attach", "--mountOptions", "noexec,nodev,nosuid", "--mountPoint", point.path,
        ]
        if p.hideLocalDisk == true { args[3] += ",nobrowse" }
        #if MOUNTLY_BENCH
          if p.hideLocalDisk != true, CommandLine.arguments.contains("--smoke-test"),
            ProcessInfo.processInfo.environment["MOUNTLY_BENCH_HIDDEN"] == "1"
          {
            args[3] += ",nobrowse"
          }
        #endif
        if bridge.edits == nil { args.append("--readOnly") }
        args.append(source.absoluteString)
        if let session = bridge.edits { args += ["--shadow", session.shadow.path] }
        let volume: MountTable.Volume
        do {
          try await launch("/usr/sbin/diskutil", args, opening: opening)
          attempted = true
          guard let current = try MountTable.volume(at: point), current.kind == claim.fileSystem
          else {
            throw Failure(L("O macOS não confirmou o disco local."))
          }
          volume = current
        } catch let issue as CommandFailure where issue.started {
          attempted = true
          // A lost exit status does not justify a second attach. Require the
          // original URL, device and shadow, then validate the disk as usual.
          guard let recovered = try? await claim.confirmImage() else { throw issue }
          volume = recovered
        }
        bridge.attachment.withLock { $0?.volume = volume }
        let props = try? point.resourceValues(forKeys: [
          .volumeIsLocalKey, .volumeIsReadOnlyKey, .volumeIsEjectableKey, .volumeURLKey,
        ])
        guard props?.volumeIsLocal == true, props?.volumeIsReadOnly == (bridge.edits == nil),
          props?.volumeIsEjectable == true,
          let actual = props?.volume, samePoint(actual, point)
        else {
          throw Failure(L("O macOS não confirmou o disco local."))
        }
        if let session = bridge.edits {
          try await session.attached(point)
        } else {
          try await bridge.image?.confirmLargeDirectories(at: point)
        }
        try checkOwner(bridge, at: point)
        return point
      }
      var flags = "noexec,nosuid,nodev"
      if !p.canWrite { flags += ",rdonly" }
      if p.hideNetworkVolume == true { flags += ",nobrowse" }
      // Supply ephemeral loopback credentials on a seekable, unlinked descriptor.
      let handle = try bridge.credentialFile()
      defer { try? handle.close() }
      let volume: MountTable.Volume
      do {
        try await launch(
          "/sbin/mount_webdav",
          ["-a0", "-S", "-o", flags, "-v", p.name, url.absoluteString, point.path], input: handle,
          opening: opening)
        attempted = true
        guard let current = try MountTable.volume(at: point), current.kind == "webdav" else {
          throw Failure(L("O volume mudou. Confira as edições e tente ejetar novamente."))
        }
        volume = current
      } catch let issue as CommandFailure where issue.started {
        attempted = true
        guard let recovered = try MountTable.volume(at: point),
          recovered.webDAV(url, readOnly: !p.canWrite)
        else { throw issue }
        volume = recovered
      }
      bridge.attachment.withLock {
        $0?.volume = volume
        if p.canWrite {
          $0?.writeRefresh = FinderWriteRefresh(point: point, source: url, volume: volume)
        }
      }
      return point
    } catch {
      if attempted {
        let pending = Unconfirmed([bridge])
        if !(await pending.releaseIfDetached()) { throw pending }
      } else {
        bridge.stop()
        if let session = bridge.edits {
          try await session.releaseUnstarted(point)
        } else {
          reserved?.removeEmpty()
        }
      }
      throw error
    }
  }
  static func isImage(_ url: URL, hfs: Bool = false) -> Bool {
    var info = statfs()
    guard statfs(url.path, &info) == 0 else { return false }
    let name = withUnsafeBytes(of: info.f_fstypename) {
      String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
    }
    return name == (hfs ? "hfs" : "exfat")
  }

  // The helper's exit status cannot establish what is mounted now. Only
  // release a bridge after an independent, non-blocking kernel snapshot.
  static func confirmDeparture(_ point: URL) throws {
    guard let mounted = try? MountTable.contains(point) else {
      throw Failure(
        L(
          "Não foi possível confirmar a ejeção. Confira os volumes montados no Utilitário de Disco antes de tentar de novo."
        ))
    }
    guard !mounted else {
      throw Failure(
        L(
          "O macOS ainda mostra um volume nesse local. Confira qual volume está montado antes de tentar ejetar de novo."
        ))
    }
  }

  @concurrent package static func ejectImage(_ url: URL, owner: Bridge?) async throws {
    guard let owner, let image = owner.image else { throw DiskAttachments.unavailable }
    try checkOwner(owner, at: url)
    let point = URL(fileURLWithPath: url.path, isDirectory: true)
    let props = try point.resourceValues(forKeys: [
      .volumeIsLocalKey, .volumeIsEjectableKey, .volumeIsReadOnlyKey, .volumeURLKey,
    ])
    guard props.volumeIsLocal == true, props.volumeIsEjectable == true,
      props.volumeIsReadOnly == (owner.edits == nil), isImage(point, hfs: image.isHFS),
      let actual = props.volume, samePoint(actual, point)
    else {
      throw Failure(L("O macOS não confirmou o disco local."))
    }
    try checkOwner(owner, at: url)
    try await launch("/usr/sbin/diskutil", ["eject", url.path])
    try confirmDeparture(url)
  }

  @concurrent package static func detach(_ url: URL, owner: Bridge? = nil) async throws {
    try checkOwner(owner, at: url)
    try await launch("/usr/sbin/diskutil", ["unmount", url.path])
    if owner != nil { try confirmDeparture(url) }
  }
}
