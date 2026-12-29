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
  if let action = env["MOUNTLY_NATIVE_ACTION"] {
    try await abandonedVerification(profile, root, action)
    return
  }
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
        try await compareShare(profile, point, file, root, old)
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

private func compareShare(
  _ profile: Profile, _ point: URL, _ file: URL, _ root: URL, _ expected: Data
) async throws {
  let local = root.appendingPathComponent("Reference.bin")
  try expected.write(to: local, options: .withoutOverwriting)
  let same = try await ShareVerification.compare(
    profile: profile, on: point, file: file, with: local)
  try #require(same.identical && same.remote.bytes == expected.count)
  let link = root.appendingPathComponent("Alias.bin")
  try FileManager.default.createSymbolicLink(at: link, withDestinationURL: local)
  for wrong in [link, file] {
    await #expect(throws: Failure.self) {
      try await ShareVerification.compare(profile: profile, on: point, file: file, with: wrong)
    }
  }
  var other = expected
  other[other.count / 2] ^= 1
  try other.write(to: local)
  let distinct = try await ShareVerification.compare(
    profile: profile, on: point, file: file, with: local)
  #expect(!distinct.identical && distinct.remote.checksum == same.remote.checksum)
  await #expect(throws: Failure.self) {
    try await ShareVerification.compare(profile: profile, on: point, file: file, with: local) {
      state in
      if case .remote(0) = state { try? expected.write(to: local, options: .atomic) }
    }
  }
  #expect(try Data(contentsOf: local) == expected)
  let cancelled = Task {
    try await ShareVerification.compare(profile: profile, on: point, file: file, with: local) {
      step in
      if case .remote(0) = step { withUnsafeCurrentTask { $0?.cancel() } }
    }
  }
  await #expect(throws: CancellationError.self) { try await cancelled.value }
  #expect(try Data(contentsOf: file) == expected)
  print(
    "PASS fresh read-only comparison, same-size difference, replacement and cancellation",
    profile.kind)
}

@Test func shareComparisonPaths() throws {
  let root = URL(fileURLWithPath: "/Volumes/Share", isDirectory: true)
  let name = "Folder/Ação, #?.txt"
  #expect(try ShareVerification.relative(root.appendingPathComponent(name), under: root) == name)
  for wrong in [
    root, root.appendingPathComponent("../Elsewhere"),
    URL(fileURLWithPath: "/Volumes/Share 1/Other.txt"),
  ] {
    #expect(throws: Failure.self) { try ShareVerification.relative(wrong, under: root) }
  }
}

/// Exercise process death using the same lock, receipt and mount flags as
/// the app. The Python fixture checks the mount table between processes.
private func abandonedVerification(_ profile: Profile, _ root: URL, _ action: String) async throws {
  let base = try VerificationMount.base(root)
  let manager = FileManager.default
  if action == "exit" {
    let hidden = try VerificationMount.create(in: base)
    let point = try await hidden.attach(profile)
    try #require(await VerificationMount.recover(in: base) == 0)
    try #require(
      try Data(contentsOf: point.appendingPathComponent("Original.txt")) == Data("keep".utf8))
    try Data().write(to: root.appendingPathComponent("crash.ready"), options: .withoutOverwriting)
    withExtendedLifetime(hidden) { Darwin._exit(74) }
  }
  try #require(action == "recover")
  let names = try manager.contentsOfDirectory(atPath: base.path)
  try #require(names.count == 1 && UUID(uuidString: names[0]) != nil)
  let folder = base.appendingPathComponent(names[0], isDirectory: true)
  let note = folder.appendingPathComponent("owner.plist", isDirectory: false)
  let marker = folder.appendingPathComponent("read/Original.txt", isDirectory: false)
  let original = try Data(contentsOf: note)
  let writer = try FileHandle(forUpdating: note)
  defer { try? writer.close() }
  try writer.write(contentsOf: Data([original[0] ^ 1]))
  try writer.synchronize()
  try #require(await VerificationMount.recover(in: base) == 1)
  try #require(try Data(contentsOf: marker) == Data("keep".utf8))
  try writer.seek(toOffset: 0)
  try writer.write(contentsOf: original)
  try writer.synchronize()
  try writer.close()
  let receipt = try DiskState.read(VerificationMount.Receipt.self, from: note)
  let owner = try #require(receipt.identity)
  let other = VerificationMount.Identity(
    first: owner.first ^ 1, second: owner.second, kind: owner.kind, source: owner.source)
  try DiskState.write(
    VerificationMount.Receipt(directory: receipt.directory, identity: other), to: note)
  try #require(await VerificationMount.recover(in: base) == 1)
  try #require(try Data(contentsOf: marker) == Data("keep".utf8))
  try DiskState.write(receipt, to: note)
  try #require(await VerificationMount.recover(in: base) == 0)
  #expect(try manager.contentsOfDirectory(atPath: base.path).isEmpty)
  print("PASS \(profile.kind.rawValue) active lock, crash recovery, damaged and stale receipts")
}

@Test func verificationPreservesUnrecognizedFiles() async throws {
  let manager = FileManager.default
  let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  try manager.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? manager.removeItem(at: root) }
  let base = try VerificationMount.base(root)
  let mount = try VerificationMount.create(in: base)
  let unrelated = mount.point.deletingLastPathComponent().appendingPathComponent("original")
  let content = Data("keep".utf8)
  try content.write(to: unrelated, options: .withoutOverwriting)
  #expect(await VerificationMount.recover(in: base) == 0)
  await #expect(throws: Failure.self) { try await mount.close() }
  #expect(await VerificationMount.recover(in: base) == 1)
  #expect(try Data(contentsOf: unrelated) == content)
  try manager.removeItem(at: unrelated)
  #expect(await VerificationMount.recover(in: base) == 0)
  let link = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
  try manager.createSymbolicLink(at: link, withDestinationURL: root)
  #expect(await VerificationMount.recover(in: base) == 1)
  #expect(try manager.destinationOfSymbolicLink(atPath: link.path) == root.path)
}
