import CryptoKit
import Foundation
import Testing

@testable import MountCore

@Test func collectionReceiptBindsEmptyFoldersNameSizeAndContents() throws {
  let catalog = try VaultCatalog([
    .init(path: "A/Empty", size: nil), .init(path: "B", size: 3),
    .init(path: "A", size: nil), .init(path: "A/F", size: 0),
  ])
  let contents = Data(SHA256.hash(data: Data("abc".utf8)))
  let empty = Data(SHA256.hash(data: Data()))
  let checks = ["B": contents, "A/F": empty]
  let receipt = try catalog.receipt(checks)
  #expect(catalog.items.map(\.path) == ["A", "A/Empty", "A/F", "B"])
  #expect(catalog.bytes == 3 && catalog.files == 2 && catalog.matchesHeader(receipt))
  #expect(try catalog.receipt(["B": empty, "A/F": contents]) != receipt)
  let marker = "\(lowerHex(SHA256.hash(data: receipt)))  Mountly.collection\n"
  let first = "\(lowerHex(contents))  B\n"
  let second = "\(lowerHex(empty))  A/F\n"
  try catalog.verifyContents(Data((first + marker + second).utf8), receipt: receipt)
  try catalog.verifyContents(Data((marker + second + first).utf8), receipt: receipt)
  let noFiles = try VaultCatalog([.init(path: "Empty", size: nil)])
  let only = try noFiles.receipt([:])
  let record = "\(lowerHex(SHA256.hash(data: only)))  Mountly.collection\n"
  try noFiles.verifyContents(Data(record.utf8), receipt: only)
  #expect(throws: Failure.self) { try noFiles.verifyContents(Data(marker.utf8), receipt: only) }
  for bad in [
    first + marker, marker + first + first, first + second, marker + first + second + "\n",
    marker + second + first.replacingOccurrences(of: "  B", with: "  b"),
    marker + second + first.replacingOccurrences(of: "  B", with: " B"),
    marker + first + second.dropLast(),
    marker + second + first.uppercased(),
    marker + second + first.replacingOccurrences(of: lowerHex(contents), with: lowerHex(empty)),
  ] {
    #expect(throws: Failure.self) { try catalog.verifyContents(Data(bad.utf8), receipt: receipt) }
  }
  let renamed = try VaultCatalog(
    catalog.items.map {
      $0.path == "A/Empty" ? .init(path: "A/Other", size: nil) : $0
    })
  #expect(try renamed.receipt(checks) != receipt)
  #expect(throws: Failure.self) {
    try renamed.verifyContents(Data((first + marker + second).utf8), receipt: receipt)
  }
  #expect(throws: Failure.self) { try catalog.receipt(["B": contents]) }
}

@Test func collectionVerificationRequiresExactPathsAtCapacity() throws {
  let paths = (0..<VaultCatalog.maxEntries).map { "Café \($0)" }
  let catalog = try VaultCatalog(paths.map { .init(path: $0, size: 0) })
  let hash = Data(SHA256.hash(data: Data()))
  let expected = try catalog.receipt(Dictionary(uniqueKeysWithValues: paths.map { ($0, hash) }))
  var listing = Data("\(lowerHex(SHA256.hash(data: expected)))  Mountly.collection\n".utf8)
  let digest = lowerHex(hash)
  for path in paths.reversed() { listing.append(Data("\(digest)  \(path)\n".utf8)) }
  try catalog.verifyContents(listing, receipt: expected)
  let other = Data(
    String(decoding: listing, as: UTF8.self).decomposedStringWithCanonicalMapping.utf8)
  #expect(throws: Failure.self) { try catalog.verifyContents(other, receipt: expected) }
  listing.append(Data("\(digest)  Extra\n".utf8))
  #expect(throws: Failure.self) { try catalog.verifyContents(listing, receipt: expected) }
}

@Test func collectionRefusesAmbiguousPathsAndOverflows() throws {
  for path in [
    "", ".", "..", "/a", "a/", "b/../a", "a//b", "a/.DS_Store",
    "Mountly.COLLECTION", "evil\nx", "C:\\a", "a:d", "cafe\u{301}", "a/b",
    String(repeating: "a", count: 144),
  ] {
    #expect(throws: Failure.self) { try VaultCatalog([.init(path: path, size: 0)]) }
  }
  for rows: [VaultCatalog.Item] in [
    [], [.init(path: "A", size: 1), .init(path: "a", size: nil)],
    [.init(path: "A", size: 0), .init(path: "A/b", size: 0)],
    [.init(path: "a", size: -1)],
    [.init(path: "A", size: Int64.max), .init(path: "B", size: 1)],
    (0...VaultCatalog.maxEntries).map { .init(path: "F\($0)", size: 1) },
  ] {
    #expect(throws: Failure.self) { try VaultCatalog(rows) }
  }
}

#if DEBUG
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_VAULT_COLLECTION"] != nil))
  func collectionVaultFixture() async throws {
    let env = ProcessInfo.processInfo.environment
    let root = URL(
      filePath: try #require(env["MOUNTLY_VAULT_COLLECTION"]), directoryHint: .isDirectory)
    let binary = URL(filePath: try #require(env["MOUNTLY_RCLONE"]))
    let password = try String(contentsOf: root.appending(path: "secret"), encoding: .utf8)
    let config = root.appending(path: "config", directoryHint: .isDirectory)
    let parent = try await LocalCopyFolder.inspect(root)
    let source = root.appending(path: "input", directoryHint: .isDirectory)
    let selection = try await LocalVault.collect([
      source.appending(path: "Café", directoryHint: .isDirectory),
      source.appending(path: "Relatório 1.bin"), source.appending(path: "vazio.bin"),
    ])
    try #require(selection.count == 7 && selection.files == 4)
    let sealed = root.appending(path: "sealed", directoryHint: .isDirectory)
    do {
      let writer = try LocalVault(password: password, binary: binary, base: config)
      try writer.seal(selection, to: sealed, in: parent) { phase, step, total in
        print("SEAL", phase, step, total)
      }
    }
    print("PASS collection sealed", selection.bytes, selection.count)
    let directory = try await LocalCopyFolder.inspect(sealed)
    try Data("Finder".utf8).write(
      to: sealed.appending(path: ".DS_Store"), options: .withoutOverwriting)
    let reader = try LocalVault(password: password, binary: binary, base: config)
    let contents = try reader.inspectContents(sealed, in: directory)
    guard case .collection(let archive) = contents else { throw LocalVault.invalid }
    #expect(archive.bytes == selection.bytes && archive.count == selection.count)
    let diskBefore = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
    let verification = try await contents.verify()
    try #require(verification == LocalVault.Check(files: 4, folders: 3))
    try #require(
      try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == diskBefore)
    let identified = try await contents.verify(identify: true)
    let reference = try #require(identified.reference)
    try Data(reference.text.utf8).write(
      to: root.appending(path: "reference"), options: .withoutOverwriting)
    let cancelled = Task.detached {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await contents.verify()
    }
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    print("PASS checked encrypted collection without a destination and cancelled a new check")
    let restored = root.appending(path: "returned", directoryHint: .isDirectory)
    try await contents.restore(to: restored, in: parent, expecting: reference) {
      phase, step, total in
      print("RESTORE", phase, step, total)
    }
    for item in selection.catalog.items where !item.directory {
      #expect(
        try fileDigest(source.appending(path: item.path))
          == fileDigest(restored.appending(path: item.path)))
    }
    try selection.check()
    try archive.check()
    print("PASS collection recovered, all local inputs still intact")
    let lab = VaultCollectionLab(root: root, parent: parent, archive: archive)
    try await lab.references(reference)
    try lab.collisions(selection)
    try await lab.cancellation(selection)
    try await lab.foreignBytes()
    try await lab.changedInput()
    try await lab.damagedInput()
    try await lab.emptyAndFlagged()
    let wrong = try LocalVault(password: UUID().uuidString, binary: binary, base: config)
    #expect(throws: Failure.self) { try wrong.inspectContents(sealed, in: directory) }
    try selection.check()
    try archive.check()
    try lab.noUnclaimedFiles()
  }
#endif

@Test func collectionRefusesLinksPackagesAndMacResourceForks() async throws {
  let fm = FileManager.default
  let root = URL.temporaryDirectory.resolvingSymlinksInPath()
    .appendingPathComponent(UUID().uuidString, isDirectory: true)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let a = root.appendingPathComponent("a")
  let b = root.appendingPathComponent("b")
  let sentinel = Data("do not remove".utf8)
  try sentinel.write(to: a, options: .withoutOverwriting)
  try fm.createSymbolicLink(at: b, withDestinationURL: a)
  await #expect(throws: Failure.self) { try await LocalVault.collect([root]) }
  try fm.removeItem(at: b)
  try fm.linkItem(at: a, to: b)
  await #expect(throws: Failure.self) { try await LocalVault.collect([root]) }
  try fm.removeItem(at: b)
  let app = root.appendingPathComponent("Example.app", isDirectory: true)
  try fm.createDirectory(at: app, withIntermediateDirectories: false)
  await #expect(throws: Failure.self) { try await LocalVault.collect([root]) }
  try #require(rmdir(app.path) == 0)
  let alias = root.appendingPathComponent("shortcut")
  let bookmark = try a.bookmarkData(
    options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
  try URL.writeBookmarkData(bookmark, to: alias)
  await #expect(throws: Failure.self) { try await LocalVault.collect([root]) }
  await #expect(throws: Failure.self) { try await LocalVault.select(alias) }
  try fm.removeItem(at: alias)
  let metadata = root.appendingPathComponent(".DS_Store")
  try sentinel.write(to: metadata, options: .withoutOverwriting)
  let selected = try await LocalVault.collect([root])
  #expect(selected.count == 2 && selected.bytes == sentinel.count)
  try AttributeFixture.attach(a)
  await #expect(throws: Failure.self) { try await LocalVault.collect([root]) }
  await #expect(throws: Failure.self) { try await LocalVault.select(a) }
  try AttributeFixture.verify(a)
  try #require(try Data(contentsOf: a) == sentinel)
  try #require(try Data(contentsOf: metadata) == sentinel)
}
