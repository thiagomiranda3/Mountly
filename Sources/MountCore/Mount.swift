import Foundation

package enum Mount {
  static func launch(_ path: String, _ args: [String], input: FileHandle = FileHandle.nullDevice)
    async throws
  {
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
      let p = Process()
      p.executableURL = URL(filePath: path)
      p.arguments = args
      p.standardInput = input
      p.standardOutput = FileHandle.nullDevice
      p.standardError = FileHandle.nullDevice
      // Report only a fixed operation name. Arguments may contain a private URL.
      let operation: String
      switch args.first {
      case "image": operation = "diskutil image attach"
      case "eject": operation = "diskutil eject"
      case "unmount": operation = "diskutil unmount"
      default: operation = URL(fileURLWithPath: path).lastPathComponent
      }
      p.terminationHandler = { process in
        if process.terminationStatus == 0 {
          c.resume()
        } else {
          c.resume(
            throwing: Failure(
              operation + " · "
                + String(
                  format: L(
                    "macOS recusou a operação (%d). Feche arquivos abertos e tente novamente."),
                  process.terminationStatus)
            ))
        }
      }
      do { try p.run() } catch { c.resume(throwing: error) }
    }
  }
  package static func attach(
    _ bridge: Bridge,
    base: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Volumes")
  ) async throws -> URL {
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
    do {
      let url = try await bridge.start()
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
        args.append(url.appendingPathComponent("Mountly.dmg").absoluteString)
        if let session = bridge.edits { args += ["--shadow", session.shadow.path] }
        try await launch("/usr/sbin/diskutil", args)
        let props = try? point.resourceValues(forKeys: [
          .volumeIsLocalKey, .volumeIsReadOnlyKey, .volumeIsEjectableKey, .volumeURLKey,
        ])
        guard props?.volumeIsLocal == true, props?.volumeIsReadOnly == (bridge.edits == nil),
          props?.volumeIsEjectable == true,
          props?.volume?.standardizedFileURL.path == point.standardizedFileURL.path
        else {
          if props?.volume?.standardizedFileURL.path == point.standardizedFileURL.path {
            try? await ejectImage(point)
          }
          throw Failure(L("O macOS não confirmou o disco local."))
        }
        do {
          if let session = bridge.edits {
            try await session.attached(point)
          } else {
            try await bridge.image?.confirmLargeDirectories(at: point)
          }
        } catch {
          try? await ejectImage(point)
          throw error
        }
        return point
      }
      var flags = "noexec,nosuid,nodev"
      if !p.canWrite { flags += ",rdonly" }
      // Supply ephemeral loopback credentials on a seekable, unlinked descriptor.
      let handle = try bridge.credentialFile()
      defer { try? handle.close() }
      try await launch(
        "/sbin/mount_webdav",
        ["-a0", "-S", "-o", flags, "-v", p.name, url.absoluteString, point.path], input: handle)
      return point
    } catch {
      bridge.stop()
      rmdir(point.path)
      throw error
    }
  }
  static func isImage(_ url: URL) -> Bool {
    var info = statfs()
    guard statfs(url.path, &info) == 0 else { return false }
    let name = withUnsafeBytes(of: info.f_fstypename) {
      String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
    }
    return name == "exfat"
  }
  package static func ejectImage(_ url: URL) async throws {
    let point = URL(fileURLWithPath: url.path, isDirectory: true)
    let props = try point.resourceValues(forKeys: [
      .volumeIsLocalKey, .volumeIsEjectableKey, .volumeIsReadOnlyKey, .volumeURLKey,
    ])
    guard props.volumeIsLocal == true, props.volumeIsEjectable == true,
      isImage(point),
      props.volume?.standardizedFileURL.path == point.standardizedFileURL.path
    else {
      throw Failure(L("O macOS não confirmou o disco local."))
    }
    try await launch("/usr/sbin/diskutil", ["eject", url.path])
  }
  package static func detach(_ url: URL) async throws {
    try await launch("/usr/sbin/diskutil", ["unmount", url.path])
  }
}
