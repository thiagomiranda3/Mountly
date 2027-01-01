import CryptoKit
import Foundation
import Testing

@testable import MountCore

@Test func hfsCatalogDateMatchesOnlyTheMountedSecondAndSize() throws {
  let missing = S3Timestamps().parse(nil)
  let epoch = 2_082_844_800
  let last = 2_212_122_495
  let samples: [(Date, Int, Int)] = [
    (missing, 0, 0),
    (Date(timeIntervalSince1970: -Double(epoch)), 0, 0),
    (Date(timeIntervalSince1970: 1 - Double(epoch)), 1, 0),
    (Date(timeIntervalSince1970: -1), epoch - 1, 0),
    (Date(timeIntervalSince1970: 0), epoch, 0),
    (Date(timeIntervalSince1970: 1), epoch + 1, 1),
    (Date(timeIntervalSince1970: 1_710_550_357.9), epoch + 1_710_550_357, 1_710_550_357),
    (Date(timeIntervalSince1970: Double(last)), Int(UInt32.max), last),
    (.distantFuture, Int(UInt32.max), last),
  ]
  for (date, encoded, expected) in samples {
    #expect(HFSFormat.stamp(date) == encoded)
    #expect(HFSFormat.unixTime(date) == expected)
    let entry = Entry(name: "value", size: 7, modified: date)
    func unchanged(_ second: Int, nanos: Int = 0, size: Int64 = 7) -> Bool {
      EditSession.unchanged(
        .init(bytes: size, time: timespec(tv_sec: second, tv_nsec: nanos)),
        previous: nil, original: entry, hfs: true)
    }
    #expect(unchanged(expected))
    #expect(!unchanged(expected + 1))
    #expect(!unchanged(expected - 1))
    #expect(!unchanged(expected, nanos: 1))
    #expect(!unchanged(expected, size: 8))
  }
}

#if DEBUG || MOUNTLY_BENCH
  // Missing S3 LastModified values, unsupported legacy dates, the Unix
  // epoch, fractional dates and the edges of the HFS+ on-disk range.
  private let clockDates: [Date] =
    [.distantPast]
    + [
      -2_082_844_801, -2_082_844_800, -2_082_844_799, -1, 0, 1, 2, 1_710_550_357.9,
      2_147_483_647, 2_147_483_648, 2_212_122_494, 2_212_122_495, 2_212_122_496,
    ].map { Date(timeIntervalSince1970: $0) }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_HFS_CLOCK"] == "1"))
  func hfsMountedDatesMatchTheOfflinePreview() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    let count = clockDates.count * 10
    let length = 4099
    let files = (0..<count).map { i in
      Entry(name: "clock-\(i).bin", size: Int64(length), modified: clockDates[i % clockDates.count])
    }
    let image = try LocalImage.directoryTestImage(files, editing: true)
    let disk = try ScratchEdit.create(
      image, in: root.appending(path: "Edit"), journal: root.appending(path: "Logs"))
    let archive = await disk.archive
    try fm.createDirectory(at: archive, withIntermediateDirectories: false)
    for (i, entry) in files.enumerated() {
      let bytes = Data(repeating: UInt8(i), count: length)
      let staging = root.appending(path: UUID().uuidString)
      try bytes.write(to: staging, options: .withoutOverwriting)
      try OriginalIntegrity.install(
        staging, as: EditSession.savedFile(archive, entry.name), size: Int64(length),
        expected: Data(SHA256.hash(data: bytes)))
    }

    let updated = Data(repeating: 240, count: length)
    let edited = files[0].name
    for pass in 0..<2 {
      let mount = try await ScratchEdit.attach(
        disk, pass == 0 ? .newMap : .verification, in: root.appending(path: "View"))
      do {
        let local = try await disk.rootURL()
        let preview = try await disk.previewChanges()
        try #require(preview.count == pass)
        #expect(
          try await disk.review(compareContent: true).map(\.path) == (pass == 0 ? [] : [edited]))
        for (i, entry) in files.enumerated() {
          let file = local.appending(path: entry.name)
          let bytes = Data(repeating: UInt8(i), count: length)
          let saved = EditSession.savedFile(archive, entry.name)
          try #require(Data(contentsOf: saved) == bytes)
          if pass == 1 && i == 0 {
            try #require(Data(contentsOf: file) == updated)
            continue
          }
          try #require(Data(contentsOf: file) == bytes)
          var info = stat()
          try #require(lstat(file.path, &info) == 0)
          #expect(info.st_mtimespec.tv_sec == HFSFormat.unixTime(entry.modified))
          #expect(info.st_mtimespec.tv_nsec == 0)
        }
        if pass == 0 {
          try updated.write(to: local.appending(path: edited))
          #expect(try await disk.previewChanges().map(\.path) == [edited])
        }
        let stats = await mount.bridge.storage.statistics()
        #expect(stats.requests == 0 && stats.bytes == 0)
      } catch {
        try await mount.close()
        throw error
      }
      try await mount.close()
    }
    try fm.removeItem(at: root)
    print("PASS HFSX clock", count, "offline originals and only the edited file after remount")
  }
#endif
