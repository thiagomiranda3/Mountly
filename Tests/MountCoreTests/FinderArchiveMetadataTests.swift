import CryptoKit
import Foundation
import Testing

@testable import MountCore

@Test func emptyArchiveClassificationRequiresEveryByteAndRecentMove() {
  let stamp = ContinuousClock.now
  let path = "Extract/__MACOSX/Folder/._Photo__"
  // Exact 120-byte AppleDouble emitted by the system archive tool.
  let sample = Data([
    0, 5, 22, 7, 0, 2, 0, 0, 77, 97, 99, 32, 79, 83, 32,
    88, 32, 32, 32, 32, 32, 32, 32, 32, 0, 2, 0, 0, 0, 9,
    0, 0, 0, 50, 0, 0, 0, 70, 0, 0, 0, 2, 0, 0, 0,
    120, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 65, 84, 84, 82, 0, 0,
    0, 0, 0, 0, 0, 120, 0, 0, 0, 120, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
  ])
  func file(_ data: Data, at name: String, moved: Bool = true) -> FinderLocks.File {
    .init(
      path: name, entry: Entry(name: name.remoteName ?? "", size: Int64(data.count)),
      digest: Data(SHA256.hash(data: data)), session: 9, initial: false, origin: .written,
      extractedAt: moved ? stamp : nil)
  }
  let item = file(sample, at: path)
  #expect(item.isEmptyArchiveRecord(at: path, session: 9, now: stamp))
  #expect(!item.isEmptyArchiveRecord(at: path, session: 10))
  #expect(!item.isEmptyArchiveRecord(at: path, session: 9, now: stamp + .seconds(60)))
  #expect(!item.isEmptyArchiveRecord(at: path, session: 9, now: stamp - .seconds(1)))
  #expect(!file(sample, at: path, moved: false).isEmptyArchiveRecord(at: path, session: 9))
  for name in [
    "Folder/._Photo__", "__MACOSX/Photo__", "Work/__MACOSX/._Photo", "__MACOSX/Folder/.___",
    "Not__MACOSX/._Photo__",
  ] {
    #expect(!file(sample, at: name).isEmptyArchiveRecord(at: name, session: 9))
    #expect(!item.isEmptyArchiveRecord(at: name, session: 9))
  }
  for i in sample.indices {
    var other = sample
    other[i] ^= 1
    #expect(!file(other, at: path).isEmptyArchiveRecord(at: path, session: 9))
  }
}

@Test func archiveCleanupHintRequiresTheSameNewFolderAndSession() {
  let time = ContinuousClock.now
  let hints = FinderCheckpoints()
  let path = "Folder/__MACOSX/Photos"
  #expect(!hints.archiveFolder(path, session: 3, recording: true))
  hints.createdFolder(path, session: 3, now: time)
  #expect(!hints.archiveFolder(path, session: 3))
  #expect(!hints.archiveFolder(path, session: 4, recording: true))
  #expect(hints.archiveFolder(path, session: 3, recording: true))
  #expect(hints.archiveFolder(path, session: 3))
  #expect(!hints.archiveFolder(path, session: 4))
  #expect(!hints.archiveFolder("Folder/__MACOSX", session: 3))
  #expect(!hints.archiveFolder(path, session: 3, now: time + .seconds(60)))
  hints.forgetFolder(path)
  #expect(!hints.archiveFolder(path, session: 3))
  hints.createdFolder(path, session: 3)
  #expect(!hints.archiveFolder(path, session: 3))
}
