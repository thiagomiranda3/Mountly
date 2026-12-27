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
      p.terminationHandler = { process in
        if process.terminationStatus == 0 {
          c.resume()
        } else {
          c.resume(
            throwing: Failure(
              String(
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
    let url = try await bridge.start()
    try fm.createDirectory(
      at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let point = base.appendingPathComponent(p.name, isDirectory: true)
    try fm.createDirectory(
      at: point, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    do {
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
  package static func detach(_ url: URL) async throws {
    try await launch("/usr/sbin/diskutil", ["unmount", url.path])
  }
}
