import Foundation
import Testing

@testable import MountCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_COPY_VOLUME"] != nil))
func checkpointRemountedVolume() throws {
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
  func openCopy() throws -> CopyCheckpoint {
    try CopyCheckpoint(profile: p, path: entry.name, entry: entry, destination: dest)
  }
  switch phase {
  case "create":
    let writer = try openCopy()
    try writer.append(part)
    try writer.save()
    try writer.append(Data(repeating: 88, count: 2048))
  case "reject":
    #expect(throws: Failure.self) { try openCopy() }
    #expect(!FileManager.default.fileExists(atPath: dest.path))
  case "resume":
    let writer = try openCopy()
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
