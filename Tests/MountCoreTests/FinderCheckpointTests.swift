import Foundation
import Testing

@testable import MountCore

func checkpointSample(key: String = "com.apple.finder.copy.source", payload: Data? = nil)
  -> Data
{
  let value = payload ?? Data(repeating: 77, count: 416)
  var bytes = Data(repeating: 0, count: 4096)
  func write(_ value: Int, _ at: Int) {
    withUnsafeBytes(of: UInt32(value).bigEndian) { bytes.replaceSubrange(at..<(at + 4), with: $0) }
  }
  write(0x51607, 0)
  write(0x20000, 4)
  bytes.replaceSubrange(8..<24, with: "Mac OS X        ".utf8)
  bytes[25] = 2
  write(9, 26)
  write(50, 30)
  write(3760, 34)
  write(2, 38)
  write(3810, 42)
  write(286, 46)
  write(0x4154_5452, 84)
  write(3810, 92)
  let start = (131 + key.utf8.count + 1 + 3) & ~3
  write(start, 96)
  write(value.count, 100)
  write(1, 116)
  write(start, 120)
  write(value.count, 124)
  bytes[130] = UInt8(key.utf8.count + 1)
  bytes.replaceSubrange(131..<(131 + key.utf8.count), with: key.utf8)
  bytes.replaceSubrange(start..<(start + value.count), with: value)
  for base in [3810, 4066] {
    write(256, base)
    write(256, base + 4)
    write(30, base + 12)
  }
  let text = "This resource fork intentionally left blank   ".utf8
  bytes.replaceSubrange(3826..<(3826 + text.count), with: text)
  bytes[4091] = 28
  write(0x001e_ffff, 4092)
  return bytes
}

@Test func finderCheckpointOnlyAcceptsCopyControls() throws {
  let item = checkpointSample()
  #expect(FinderCheckpoints.isCopyProgress(item, continuing: false))
  for length in stride(from: 240, through: 1024, by: 16) {
    let source = checkpointSample(payload: Data(repeating: 7, count: length))
    #expect(FinderCheckpoints.isCopyProgress(source, continuing: false))
    var metadata = source
    metadata[50] = 1
    #expect(!FinderCheckpoints.isCopyProgress(metadata, continuing: true))
  }
  for length in [
    1, 224, 239, 241, 255, 257, 287, 289, 351, 353, 367, 369, 415, 417, 1023, 1025, 1040,
  ] {
    let unknown = checkpointSample(payload: Data(repeating: 7, count: length))
    #expect(!FinderCheckpoints.isCopyProgress(unknown, continuing: true))
  }
  #expect(!FinderCheckpoints.isCopyProgress(item.dropLast(), continuing: true))
  #expect(!FinderCheckpoints.isCopyProgress(item + Data([0]), continuing: true))
  for key in [
    "com.apple.metadata:_kMDItemUserTags", "org.mountly.example", "com.apple.FinderInfo",
    "com.apple.finder.copy.source.other",
  ] {
    #expect(!FinderCheckpoints.isCopyProgress(checkpointSample(key: key), continuing: true))
  }
  let resumeKey = "com.apple.metadata:kMDItemResumableCopy"
  let markKey = "com.apple.finder.copy.checkpoint#N"
  let marker = try PropertyListSerialization.data(
    fromPropertyList: true, format: .binary, options: 0)
  let continuation = checkpointSample(key: resumeKey, payload: marker)
  let wrong = try PropertyListSerialization.data(
    fromPropertyList: false, format: .binary, options: 0)
  #expect(
    !FinderCheckpoints.isCopyProgress(
      checkpointSample(key: resumeKey, payload: wrong), continuing: true))
  #expect(!FinderCheckpoints.isCopyProgress(checkpointSample(payload: marker), continuing: false))
  #expect(!FinderCheckpoints.isCopyProgress(checkpointSample(key: markKey), continuing: true))
  let checkpoint = checkpointSample(key: markKey, payload: Data(repeating: 1, count: 8))
  #expect(FinderCheckpoints.isCopyProgress(checkpoint, continuing: true))
  #expect(!FinderCheckpoints.isCopyProgress(checkpoint, continuing: false))
  #expect(!FinderCheckpoints.isCopyProgress(continuation, continuing: false))
  #expect(FinderCheckpoints.isCopyProgress(continuation, continuing: true))
  var aligned = continuation
  aligned[171] = 0x6a
  #expect(FinderCheckpoints.isCopyProgress(aligned, continuing: true))
  aligned[170] = 1
  #expect(!FinderCheckpoints.isCopyProgress(aligned, continuing: true))
  var padded = checkpoint
  padded[166] = 0x91
  padded[167] = 0x92
  #expect(FinderCheckpoints.isCopyProgress(padded, continuing: true))
  padded[168 + 8] = 1
  #expect(!FinderCheckpoints.isCopyProgress(padded, continuing: true))
  for offset in [
    0, 7, 8, 25, 26, 39, 50, 60, 82, 84, 92, 96, 99, 100, 107, 116, 119, 120, 124, 128, 130, 131,
    158, 1024, 3810, 3850, 4037, 4095,
  ] {
    var other = item
    other[offset] ^= 0xff
    #expect(!FinderCheckpoints.isCopyProgress(other, continuing: true), "offset \(offset)")
  }
}

@Test func finderCheckpointRequiresTheJustCreatedFolderInTheSameSession() {
  let checkpoints = FinderCheckpoints()
  let now = ContinuousClock.now
  let path = "Álbum/._Férias"
  #expect(!checkpoints.recognizesFolder(path, session: 1, now: now))
  checkpoints.createdFolder("Álbum/Férias", session: 1, now: now)
  #expect(checkpoints.recognizesFolder(path, session: 1, now: now))
  #expect(!checkpoints.recognizesFolder(path, session: 2, now: now))
  #expect(!checkpoints.recognizesFolder("._Férias", session: 1, now: now))
  #expect(!checkpoints.recognizesFolder(path, session: 1, now: now + .seconds(60)))
  checkpoints.forgetFolder("Álbum/Férias")
  #expect(!checkpoints.recognizesFolder(path, session: 1, now: now))
  checkpoints.createdFolder("Álbum/Férias", session: 1, now: now)
  checkpoints.remove(path)
  #expect(!checkpoints.recognizesFolder(path, session: 1, now: now))
}
