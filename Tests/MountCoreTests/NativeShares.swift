import Foundation
import Testing

@testable import MountCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_NATIVE_PORT"] != nil))
func nativeShareVolume() async throws {
  let env = ProcessInfo.processInfo.environment
  let root = URL(fileURLWithPath: try #require(env["MOUNTLY_NATIVE_ROOT"]), isDirectory: true)
  let target = root.appendingPathComponent("volume", isDirectory: true)
  var profile = Profile()
  profile.name = "Mountly " + String(profile.id.uuidString.prefix(6))
  profile.host = "127.0.0.1"
  profile.kind = env["MOUNTLY_NATIVE_KIND"] == "smb" ? .smb : .nfs
  profile.port = try #require(env["MOUNTLY_NATIVE_PORT"].flatMap(Int.init))
  if profile.kind == .smb {
    profile.smbGuest = true
  } else {
    let service = try #require(env["MOUNTLY_NATIVE_MOUNT_PORT"].flatMap(Int.init))
    profile.nfsMountPort = service
  }
  profile.root = try #require(env["MOUNTLY_NATIVE_SHARE"])
  let count = (8 << 20) + 313
  for phase in 0..<3 {
    profile.readOnly = phase != 1
    let point = try await Mount.attachShare(profile, interactive: false, at: target)
    try #require(point.standardizedFileURL.path == target.standardizedFileURL.path)
    do {
      var info = statfs()
      try #require(statfs(point.path, &info) == 0)
      let kind = withUnsafeBytes(of: info.f_fstypename) {
        String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
      }
      try #require(kind == (profile.kind == .smb ? "smbfs" : "nfs"))
      let restrictions = UInt32(MNT_NODEV | MNT_NOEXEC | MNT_NOSUID)
      #expect((info.f_flags & restrictions) == restrictions)
      #expect((info.f_flags & UInt32(MNT_RDONLY) != 0) == profile.readOnly)
      let marker = point.appendingPathComponent("Original.txt")
      #expect(try Data(contentsOf: marker) == Data("keep".utf8))
      let file = point.appendingPathComponent("Target.bin")
      let old = try Data(contentsOf: file)
      try #require(old == Data(repeating: phase == 2 ? 66 : 65, count: count))
      if phase == 2 {
        let other = root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        defer { rmdir(other.path) }
        let check = try await Mount.attachShare(profile, interactive: false, at: other)
        try #require(check.path == other.path)
        var twin = stat()
        var original = stat()
        #expect(lstat(check.path, &twin) == 0 && lstat(point.path, &original) == 0)
        #expect(twin.st_dev != original.st_dev)
        #expect(try Data(contentsOf: check.appendingPathComponent("Target.bin")) == old)
        try await Mount.detach(check)
        print("PASS fresh read-only mount alongside current share")
      }
      if profile.readOnly {
        let blocked = point.appendingPathComponent("Denied.txt")
        #expect(throws: (any Error).self) {
          try Data("denied".utf8).write(to: blocked, options: .withoutOverwriting)
        }
        print("PASS \(profile.kind.rawValue) read-only \(phase), exact bytes \(old.count)")
      } else {
        let writer = try FileHandle(forUpdating: file)
        defer { try? writer.close() }
        try Data().write(to: root.appendingPathComponent("armed"), options: .withoutOverwriting)
        let start = ContinuousClock.now
        var operation = "write"
        do {
          for offset in stride(from: 0, to: count, by: 1 << 20) {
            try writer.write(contentsOf: Data(repeating: 66, count: min(count - offset, 1 << 20)))
          }
          operation = "fsync"
          try writer.synchronize()
          operation = "close"
          try writer.close()
          print("Native \(profile.kind.rawValue) confirmed in \(start.duration(to: .now))")
        } catch {
          let failure = error as NSError
          let underlying = failure.userInfo[NSUnderlyingErrorKey] as? NSError ?? failure
          print(
            "Native \(profile.kind.rawValue) unconfirmed during \(operation), \(underlying.domain) \(underlying.code)"
          )
          guard profile.kind == .smb, underlying.domain == NSPOSIXErrorDomain,
            underlying.code == Int(ENXIO)
          else { throw error }
          // A lost acknowledgement is not success. Never resend. A fresh
          // read-only mount and the independent server oracle are mandatory.
        }
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("dropped").path))
      }
    } catch { Issue.record(error) }
    try await Mount.detach(point)
  }
}
