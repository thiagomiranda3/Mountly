import Foundation
import Testing

@testable import MountCore

@Test func localMacArchive() async throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let source = root.appendingPathComponent("Arquivo café.bin")
  let sibling = root.appendingPathComponent("do-not-include")
  let original = Data(repeating: 4, count: (2 << 20) + 177)
  try original.write(to: source)
  try Data("private".utf8).write(to: sibling)
  try AttributeFixture.attach(source)
  let archive = try await MacArchive.prepare(source)
  let target = root.appendingPathComponent("archive.aar")
  try await archive.save(to: target)
  #expect(try fileDigest(target) == archive.digest)
  await #expect(throws: Failure.self) { try await archive.save(to: sibling) }
  #expect(try Data(contentsOf: sibling) == Data("private".utf8))
  let alias = root.appendingPathComponent("link")
  try fm.createSymbolicLink(at: alias, withDestinationURL: source)
  await #expect(throws: Failure.self) { try await MacArchive.prepare(alias) }
  await #expect(throws: Failure.self) { try await MacArchive.prepare(root) }
  let file = try FileHandle(forWritingTo: archive.file)
  try file.write(contentsOf: Data("CORRUPT".utf8))
  try file.close()
  let damaged = root.appendingPathComponent("damaged.aar")
  await #expect(throws: Failure.self) { try await archive.save(to: damaged) }
  #expect(!fm.fileExists(atPath: damaged.path))
  #expect(try Data(contentsOf: source) == original)
  try AttributeFixture.verify(source)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_MAC_FILE_ROOT"] != nil))
func macArchiveLaboratory() async throws {
  let env = ProcessInfo.processInfo.environment
  let root = URL(filePath: try #require(env["MOUNTLY_MAC_FILE_ROOT"]), directoryHint: .isDirectory)
  let ports = try #require(env["MOUNTLY_TEST_PORTS"]?.split(separator: ","))
  let input = root.appendingPathComponent("Ação.txt")
  try Data("mac file".utf8).write(to: input)
  try AttributeFixture.attach(input)
  try FileManager.default.setAttributes(
    [.modificationDate: Date(timeIntervalSince1970: 1_884_000_883.375)],
    ofItemAtPath: input.path)
  let archive = try await MacArchive.prepare(input)
  let journal = root.appendingPathComponent("Pending")
  try #require(ports.count == fixtureProviders.count)
  for (kind, port) in zip(fixtureProviders, ports) {
    var p = Profile()
    p.kind = kind
    p.name = "Archive " + kind.rawValue
    p.host = "127.0.0.1"
    p.user = "fixture"
    p.port = try #require(Int(port))
    p.known = env["MOUNTLY_TEST_HOSTS"]!
    p.allowPlain = true
    p.readOnly = false
    p.root = "Portable-" + kind.rawValue
    if kind == .s3 { p.bucket = "mountly-test" }
    if p.kind.usesFTP { p.exclusiveFTPWriter = true }
    let storage = try Storage(Account(p, secret: "test-only"))
    let path = try await storage.sendArchive(archive, in: "", journals: journal)
    let entry = try await storage.stat(path)
    #expect(entry.size == archive.size)
    let destination = root.appendingPathComponent(kind.rawValue + ".aar")
    try await storage.download(
      path, to: destination, control: DownloadControl(),
      verifiedCopy: true
    ) { _, _ in }
    #expect(try fileDigest(destination) == archive.digest)
    let modified = try destination.resourceValues(forKeys: [.contentModificationDateKey])
      .contentModificationDate
    if entry.modified.timeIntervalSince1970 > 0 {
      #expect(abs(try #require(modified).timeIntervalSince(entry.modified)) < 0.001)
    }
    // A retry is a create-only operation. Never overwrite a previous copy.
    await #expect(throws: Failure.self) {
      try await storage.sendArchive(archive, in: "", journals: journal)
    }
    #expect(try await storage.stat(path) == entry)
    let base = journal.appendingPathComponent(p.id.uuidString)
    let records = try FileManager.default.contentsOfDirectory(
      at: base, includingPropertiesForKeys: nil)
    try #require(records.count == 1)
    let record = try PendingUpload(folder: records[0])
    #expect(try fileDigest(record.file) == archive.digest)
    print("PASS Mac archive upload, verified download, remote mtime, duplicate refused", kind)
  }
  try AttributeFixture.verify(input)
}

@Test func archivePreservesIndependentTimestamps() async throws {
  try await exerciseArchiveDates(in: FileManager.default.temporaryDirectory)
}

func exerciseArchiveDates(in base: URL, export: URL? = nil) async throws {
  let fm = FileManager.default
  let root = base.appendingPathComponent("Mountly-Date-" + UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let source = root.appendingPathComponent("datas.txt")
  try Data("sample".utf8).write(to: source, options: .withoutOverwriting)
  try AttributeFixture.attach(source)
  var fields = attrlist()
  fields.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
  fields.commonattr = attrgroup_t(ATTR_CMN_CRTIME | ATTR_CMN_MODTIME)
  let times: [(Int, Int)] = [
    (0, 0), (11, 37), (900_000_000, 890_000_000), (999_999_999, 999_999_999),
    (150_000_000, 160_000_000), (40_000_000, 70_000_000), (200_000_000, 200_000_000),
    (0, 999_000_000),
  ]
  var expectations = [[Int]]()
  if let export { try fm.createDirectory(at: export, withIntermediateDirectories: false) }
  func stamps() throws -> [Int] {
    var s = stat()
    try #require(lstat(source.path, &s) == 0)
    return [
      s.st_birthtimespec.tv_sec, s.st_birthtimespec.tv_nsec,
      s.st_mtimespec.tv_sec, s.st_mtimespec.tv_nsec,
    ]
  }
  for delta in [-1, 0, 1] {
    for (created, modified) in times {
      var dates = [
        timespec(tv_sec: 1_745_000_001 + delta, tv_nsec: created),
        timespec(tv_sec: 1_745_000_001, tv_nsec: modified),
      ]
      let ok = dates.withUnsafeMutableBytes { raw in
        setattrlist(source.path, &fields, raw.baseAddress, raw.count, UInt32(FSOPT_NOFOLLOW))
      }
      try #require(ok == 0)
      let expected = try stamps()
      let archive = try await MacArchive.prepare(source)
      try #require(try stamps() == expected)
      if let export {
        try await archive.save(
          to: export.appendingPathComponent(String(expectations.count) + ".aar"))
      }
      expectations.append(expected)
    }
  }
  try #require(
    expectations.count == 24
      && expectations.contains {
        $0[0] != $0[2] || $0[1] != $0[3]
      })
  if let export {
    try JSONEncoder().encode(expectations).write(
      to: export.appendingPathComponent("dates.json"), options: .withoutOverwriting)
  }
  try AttributeFixture.verify(source)
  print("PASS 24 independent creation and modification times, source attributes retained")
}
