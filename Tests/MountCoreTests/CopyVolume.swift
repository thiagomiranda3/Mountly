import Foundation
import Testing

@testable import MountCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_COPY_VOLUME"] != nil))
func checkpointRemountedVolume() async throws {
  let env = ProcessInfo.processInfo.environment
  let root = URL(filePath: try #require(env["MOUNTLY_COPY_VOLUME"]), directoryHint: .isDirectory)
  let phase = try #require(env["MOUNTLY_COPY_VOLUME_PHASE"])
  let dest = root.appendingPathComponent("saved.bin")
  var p = Profile()
  p.name = "Reattach"
  p.kind = .s3
  p.bucket = "test"
  p.id = try #require(UUID(uuidString: env["MOUNTLY_COPY_VOLUME_ID"] ?? ""))
  let part = Data(repeating: 83, count: 128 << 10)
  let tail = Data(repeating: 84, count: 4096)
  let entry = Entry(name: "remote", size: Int64(part.count + tail.count), etag: "\"version\"")
  func openCopy() async throws -> CopyCheckpoint {
    try await CopyCheckpoint(profile: p, path: entry.name, entry: entry, destination: dest)
  }
  switch phase {
  case "create":
    let writer = try await openCopy()
    try writer.append(part)
    try writer.save()
    try writer.append(Data(repeating: 88, count: 2048))
  case "reject":
    await #expect(throws: Failure.self) { _ = try await openCopy() }
    #expect(!FileManager.default.fileExists(atPath: dest.path))
  case "resume":
    let writer = try await openCopy()
    try #require(writer.offset == part.count)
    #expect(try Data(contentsOf: writer.temp) == part)
    try writer.append(tail)
    try writer.save()
    try writer.publish(to: dest)
    writer.clean(published: true)
    #expect(try Data(contentsOf: dest) == part + tail)
  default:
    Issue.record("Unknown volume phase")
  }
}

@Test func checkpointDeviceReuseRequiresMatchingUUID() throws {
  let root = URL.temporaryDirectory
  var info = stat()
  try #require(lstat(root.path, &info) == 0)
  let current = CopyNode(info)
  let volume = CopyVolume(at: root, device: current.device)
  // Older records can resume only with the exact device and node.
  #expect(volume.matches(current, volume: nil, current: current))
  #expect(!volume.matches(current, volume: UUID(), current: current))
  info.st_dev &+= 1
  let otherDevice = CopyNode(info)
  #expect(!volume.matches(otherDevice, volume: nil, current: current))
  #expect(!volume.matches(current, volume: volume.uuid, current: otherDevice))
  if let uuid = volume.uuid {
    #expect(volume.matches(otherDevice, volume: uuid, current: current))
    info.st_ino &+= 1
    #expect(!volume.matches(CopyNode(info), volume: uuid, current: current))
    info.st_ino &-= 1
    info.st_birthtimespec.tv_sec &+= 1
    #expect(!volume.matches(CopyNode(info), volume: uuid, current: current))
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_COPY_VOLUME"] != nil))
func verifiedRemovableExport() async throws {
  let folder = try #require(ProcessInfo.processInfo.environment["MOUNTLY_COPY_VOLUME"])
  let volume = URL(filePath: folder, directoryHint: .isDirectory)
  let root = volume.appending(path: UUID().uuidString, directoryHint: .isDirectory)
  let fm = FileManager.default
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let selected = try await LocalCopyFolder.inspect(root)
  let source = URL.temporaryDirectory.appending(path: UUID().uuidString)
  let data = Data(repeating: 57, count: (2 << 20) + 137)
  try data.write(to: source, options: .withoutOverwriting)
  defer { try? fm.removeItem(at: source) }
  try AttributeFixture.attach(source)
  let digest = try fileDigest(source)
  #if DEBUG
    if volume.lastPathComponent == "exfat" {
      try checkReservations(root: root, selected: selected, source: source, digest: digest)
    }
  #endif
  for metadata in [false, true] {
    let url = root.appending(path: metadata ? "com atributos.bin" : "cópia.bin")
    let target = try ExportFile(url, in: selected)
    try target.copy(from: source, digest: digest, metadata: metadata)
    #expect(try fileDigest(url) == digest)
    if metadata { try AttributeFixture.verify(url) }
    #expect(throws: Failure.self) { try ExportFile(url, in: selected) }
    let confirmed = try await EditSession.RetainedCopy.select(url, in: selected)
    try confirmed.validate()
  }
  let leftovers = try fm.contentsOfDirectory(atPath: root.path).filter { $0.contains(".partial") }
  #expect(leftovers.isEmpty)
  print(
    "PASS removable export", volume.lastPathComponent, data.count, "bytes, tags, fork and collision"
  )
}

#if DEBUG
  private func checkReservations(
    root: URL, selected: LocalCopyFolder, source: URL, digest: Data
  ) throws {
    let other = Data("existing file".utf8)
    let large = root.appending(path: "cannot-fit")
    let insufficient = try ExportFile(large, in: selected)
    #expect(throws: Failure.self) {
      try insufficient.publish(
        requiredBytes: Int64.max,
        write: { _, _ in
          Issue.record("Reserved a file larger than the volume")
        }, verify: { _ in })
    }
    #expect(!FileManager.default.fileExists(atPath: large.path))
    let raced = root.appending(path: "race")
    let occupied = try ExportFile(raced, in: selected)
    ExportFile.$intercept.withValue({ step, _ in
      if step == .creating { try other.write(to: raced, options: .withoutOverwriting) }
    }) {
      #expect(throws: Failure.self) { try occupied.copy(from: source, digest: digest) }
    }
    #expect(try Data(contentsOf: raced) == other)
    let sidecar = root.appending(path: "._new")
    try other.write(to: sidecar, options: .withoutOverwriting)
    #expect(throws: Failure.self) { try ExportFile(root.appending(path: "new"), in: selected) }
    #expect(try Data(contentsOf: sidecar) == other)
    let cancel = root.appending(path: "cancel")
    let cancelled = try ExportFile(cancel, in: selected)
    ExportFile.$intercept.withValue({ step, _ in
      if step == .publishing { throw CancellationError() }
    }) {
      #expect(throws: Failure.self) { try cancelled.copy(from: source, digest: digest) }
    }
    var state = stat()
    #expect(lstat(cancel.path, &state) == 0 && state.st_flags & UInt32(UF_HIDDEN) != 0)
    let swapped = root.appending(path: "swapped")
    let moved = root.appending(path: "moved")
    let guarded = try ExportFile(swapped, in: selected)
    ExportFile.$intercept.withValue({ step, _ in
      if step == .publishing {
        try FileManager.default.moveItem(at: swapped, to: moved)
        try other.write(to: swapped, options: .withoutOverwriting)
      }
    }) {
      #expect(throws: Failure.self) { try guarded.copy(from: source, digest: digest) }
    }
    #expect(try Data(contentsOf: swapped) == other)
    #expect(try fileDigest(moved) == digest)
    #expect(try fileDigest(source) == digest)
    let empty = root.appending(path: "empty")
    let blank = root.appending(path: "blank")
    try Data().write(to: blank, options: .withoutOverwriting)
    try ExportFile(empty, in: selected).copy(from: nil, digest: fileDigest(blank))
    #expect(try Data(contentsOf: empty).isEmpty)
    print("PASS exFAT empty file, cancellation, name collision, replacement and orphaned sidecar")
  }

  @Test(
    .enabled(
      if: ProcessInfo.processInfo.environment["MOUNTLY_COPY_VOLUME_PHASE"]?.hasPrefix("export-")
        == true))
  func interruptedExFATExport() async throws {
    let env = ProcessInfo.processInfo.environment
    let volume = URL(
      filePath: try #require(env["MOUNTLY_COPY_VOLUME"]), directoryHint: .isDirectory)
    let id = try #require(UUID(uuidString: env["MOUNTLY_COPY_VOLUME_ID"] ?? ""))
    let root = volume.appending(path: id.uuidString, directoryHint: .isDirectory)
    let fm = FileManager.default
    let bytes = Data(repeating: 52, count: (512 << 10) + 17)
    let good = root.appending(path: "complete")
    let interrupted = root.appending(path: "interrupted")
    let source = root.appending(path: "source")
    if env["MOUNTLY_COPY_VOLUME_PHASE"] == "export-cut" {
      try fm.createDirectory(at: root, withIntermediateDirectories: false)
      try bytes.write(to: source, options: .withoutOverwriting)
      try AttributeFixture.attach(source)
      let selected = try await LocalCopyFolder.inspect(root)
      let target = try ExportFile(good, in: selected)
      try target.copy(from: source, digest: fileDigest(source), metadata: true)
      try ExportFile(interrupted, in: selected).publish { file, _ in
        try file.write(contentsOf: bytes.prefix(128 << 10))
        try RecoverySync.commit(file.fileDescriptor)
        try FileHandle.standardError.write(contentsOf: Data("INTERRUPT reserved exFAT\n".utf8))
        Darwin._exit(79)
      } verify: { _ in
        Issue.record("Unexpected completion")
      }
    }
    try #require(env["MOUNTLY_COPY_VOLUME_PHASE"] == "export-resume")
    var state = stat()
    try #require(lstat(interrupted.path, &state) == 0 && state.st_flags & UInt32(UF_HIDDEN) != 0)
    #expect(try Data(contentsOf: interrupted) == bytes.prefix(128 << 10))
    #expect(try Data(contentsOf: source) == bytes)
    #expect(try Data(contentsOf: good) == bytes)
    #expect(lstat(good.path, &state) == 0 && state.st_flags & UInt32(UF_HIDDEN) == 0)
    try AttributeFixture.verify(source)
    try AttributeFixture.verify(good)
    let selected = try await LocalCopyFolder.inspect(root)
    #expect(throws: Failure.self) { try ExportFile(interrupted, in: selected) }
    let digest = try fileDigest(source)
    let retry = root.appending(path: "other")
    try ExportFile(retry, in: selected).copy(from: source, digest: digest, metadata: true)
    #expect(try fileDigest(retry) == digest)
    try AttributeFixture.verify(retry)
    print(
      "PASS interrupted exFAT reservation hidden after reattach, independent retry and metadata")
  }
#endif
