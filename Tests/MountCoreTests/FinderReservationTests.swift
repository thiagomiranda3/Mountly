import CryptoKit
import Foundation
import Testing

@testable import MountCore

extension FinderReservations {
  fileprivate func visible(_ items: [Entry], in path: String) -> [Entry] {
    FinderDirectory(entries: items, offsets: offsets(items, in: path)).materialized
  }
}

private func reservationScratch() -> URL {
  URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
}

@Test func finderReservationRequiresOriginAndAnEmptyFile() throws {
  let base = reservationScratch()
  defer { try? FileManager.default.removeItem(at: base) }
  var p = Profile()
  p.kind = .sftp
  p.host = "a.invalid"
  p.root = "initial"
  p.readOnly = false
  let directory = "Ação"
  let path = directory + "/Test"
  let journal = try Journal(profile: p, path: path, size: 5, version: "zero", base: base)
  try Data("bytes".utf8).write(to: journal.file)
  let hash = try fileDigest(journal.file)
  try journal.beginUpload(hash)
  let names = try journal.saveLocations(
    profile: p, path: path, replacing: true, content: hash, companion: .empty)
  let marker = try #require(names.backup?.remoteName)
  #expect(marker == (try PendingUpload(folder: journal.folder).locations?.backup?.remoteName))
  #expect(marker.hasPrefix(FinderReservations.prefix + names.transaction.uuidString + "-"))
  // Same target reopened read-only, including via another connection.
  let originalID = p.id
  p.id = UUID()
  p.readOnly = true
  let viewer = FinderReservations(profile: p, root: base)
  let ordinary = [
    Entry(name: marker, size: 1), Entry(name: marker, directory: true),
    Entry(name: marker.lowercased()), Entry(name: marker + ".copy"),
    Entry(name: String(marker.dropLast()) + (marker.last == "0" ? "1" : "0")),
    Entry(name: FinderReservations.prefix + UUID().uuidString),
    Entry(name: ".Mountly-metadata-" + UUID().uuidString),
    Entry(name: "Mountly-backup-" + names.transaction.uuidString),
    Entry(name: ".hidden"), Entry(name: "Test"),
  ]
  let entries = [Entry(name: marker)] + ordinary
  #expect(viewer.visible(entries, in: directory) == ordinary)
  #expect(viewer.visible(entries, in: "New") == entries)
  #expect(viewer.visible(entries, in: directory.decomposedStringWithCanonicalMapping) == entries)
  let unknown = reservationScratch()
  #expect(FinderReservations(profile: p, root: unknown).visible(entries, in: directory) == entries)
  #expect(!FileManager.default.fileExists(atPath: unknown.path))
  for change in 0..<6 {
    var other = p
    switch change {
    case 0: other.root = "changed"
    case 1: other.port += 1
    case 2: other.host = "b.invalid"
    case 3: other.user += "x"
    case 4: other.allowPlain.toggle()
    default: other.kind = .dav
    }
    let different = FinderReservations(profile: other, root: base)
    #expect(different.visible(entries, in: directory) == entries)
  }
  #expect(!UpdateInstaller.journalsClear(base))
  try journal.confirmed()
  #expect(UpdateInstaller.journalsClear(base))
  #expect(try !Journal.hasPending(originalID, base: base))
  #expect(viewer.visible(entries, in: directory) == ordinary)
  let broken = Data("unreadable".utf8)
  let changed = broken.withUnsafeBytes {
    setxattr(base.path, FinderReservations.attribute, $0.baseAddress, $0.count, 0, XATTR_REPLACE)
  }
  try #require(changed == 0)
  #expect(viewer.visible(entries, in: directory) == entries)
  #expect(viewer.issue(UUID(), directory: directory) == nil)
  #expect(getxattr(base.path, FinderReservations.attribute, nil, 0, 0, 0) == broken.count)
  #expect(UpdateInstaller.journalsClear(base))
}

@Test func finderReservationConcurrentFirstUse() async throws {
  let root = reservationScratch()
  defer { try? FileManager.default.removeItem(at: root) }
  let profile = Profile()
  try Journal.prepareDirectory(for: profile.id, base: root)
  let owner = FinderReservations(profile: profile, root: root)
  try await withThrowingTaskGroup(of: Entry.self) { group in
    for _ in 0..<12 {
      group.addTask {
        let id = UUID()
        let proof = try #require(owner.issue(id, directory: ""))
        return Entry(name: FinderReservations.name(id, proof: proof))
      }
    }
    var results = [Entry]()
    for try await name in group { results.append(name) }
    #expect(Set(results.map(\.name)).count == 12)
    #expect(owner.visible(results, in: "").isEmpty)
  }
  #expect(try !Journal.hasPending(profile.id, base: root))
}

@Test func finderReservationKeepsRedirectedStateVisible() throws {
  let root = reservationScratch()
  defer { try? FileManager.default.removeItem(at: root) }
  let profile = Profile()
  try Journal.prepareDirectory(for: profile.id, base: root)
  let owner = FinderReservations(profile: profile, root: root)
  let id = UUID()
  let proof = try #require(owner.issue(id, directory: ""))
  let entries = [Entry(name: FinderReservations.name(id, proof: proof))]
  let link = root.appending(path: "other")
  try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
  let redirected = FinderReservations(profile: profile, root: link)
  #expect(redirected.visible(entries, in: "") == entries)
  #expect(redirected.issue(id, directory: "") == nil)
  #expect(owner.visible(entries, in: "").isEmpty)
}

private func emptyReceipt(_ owner: FinderReservations, in folder: String) throws -> Entry {
  let id = UUID()
  let proof = try #require(owner.issue(id, directory: folder))
  return Entry(name: FinderReservations.name(id, proof: proof))
}

@Test func finderReservationFollowsOnlyTheMovedFolderAndItsDescendants() throws {
  let root = reservationScratch()
  defer { try? FileManager.default.removeItem(at: root) }
  var p = Profile()
  p.kind = .sftp
  try Journal.prepareDirectory(for: p.id, base: root)
  let owner = FinderReservations(profile: p, root: root)
  let direct = try emptyReceipt(owner, in: "A")
  let nested = try emptyReceipt(owner, in: "A/Á/Relatório.rtfd")
  let sibling = try emptyReceipt(owner, in: "AB")
  let stranger = try emptyReceipt(owner, in: "B")
  #expect(owner.visible([direct], in: "B") == [direct])
  owner.relocated("A", to: "B")
  let recreated = try emptyReceipt(owner, in: "A")
  owner.relocated("B/Á", to: "B/One")
  owner.relocated("B", to: "Archive/Two")
  p.id = UUID()
  p.readOnly = true
  let viewer = FinderReservations(profile: p, root: root)
  let all = [direct, nested, sibling, stranger, recreated]
  #expect(viewer.visible(all, in: "A") == [direct, nested, sibling, stranger])
  #expect(viewer.visible(all, in: "B") == all)
  #expect(viewer.visible(all, in: "AB") == [direct, nested, stranger, recreated])
  #expect(viewer.visible(all, in: "Archive/Two") == [nested, sibling, stranger, recreated])
  #expect(viewer.visible(all, in: "Archive/Two/Á/Relatório.rtfd") == all)
  let now = "Archive/Two/One/Relatório.rtfd"
  #expect(viewer.visible(all, in: now) == [direct, sibling, stranger, recreated])
  let other = [Entry(name: nested.name, size: 1), Entry(name: nested.name, directory: true)]
  #expect(viewer.visible(other, in: now) == other)
  // Reusing a name cannot revive reservations from a different service.
  p.kind = .dav
  let different = FinderReservations(profile: p, root: root)
  #expect(different.visible(all, in: now) == all)
  #expect(different.visible(all, in: "Archive/Two") == all)
  #expect(try !Journal.hasPending(p.id, base: root))
  #expect(UpdateInstaller.journalsClear(root))
}

@Test func finderReservationConcurrentMovesAndDamagedHints() async throws {
  let root = reservationScratch()
  defer { try? FileManager.default.removeItem(at: root) }
  let p = Profile()
  try Journal.prepareDirectory(for: p.id, base: root)
  let owner = FinderReservations(profile: p, root: root)
  let count = 24
  let files = try (0..<count).map { try emptyReceipt(owner, in: "from-\($0)/Folder") }
  await withTaskGroup(of: Void.self) { group in
    for i in 0..<count {
      group.addTask { owner.relocated("from-\(i)", to: "to-\(i)") }
    }
  }
  for (i, file) in files.enumerated() {
    #expect(owner.visible([file], in: "to-\(i)/Folder").isEmpty)
    #expect(owner.visible([file], in: "from-\(i)/Folder") == [file])
  }
  let attribute = FinderReservationFolders.attribute
  // Even a well-sized but unverified table cannot suppress a file.
  var invalid = Data(repeating: 0, count: 32 + count * 128)
  for _ in 0..<2 {
    let result = invalid.withUnsafeBytes {
      setxattr(root.path, attribute, $0.baseAddress, $0.count, 0, XATTR_REPLACE)
    }
    try #require(result == 0)
    #expect(owner.visible(files, in: "to-0/Folder") == files)
    #expect(owner.issue(UUID(), directory: "A") == nil)
    owner.relocated("from-1", to: "to-1")
    #expect(owner.visible(files, in: "to-1/Folder") == files)
    invalid.removeLast()
  }
}

@Test func finderReservationHistoryStaysBoundedWithoutSharingFolderIdentities() {
  let volume = Data(repeating: 0x0c, count: 32)
  var history = FinderReservationFolders()
  func relocate(_ path: String, to destination: String, on volume: Data) -> Bool {
    history.relocate(path, to: destination, on: volume)
  }
  let initial = history.identity("Original/Inside", on: volume)
  #expect(!relocate("A", to: "A", on: volume))
  #expect(!relocate("A/B", to: "A", on: volume))
  #expect(!relocate("A", to: "A/B", on: volume))
  #expect(relocate("Original", to: "First", on: volume))
  #expect(history.identity("First/Inside", on: volume) == initial)
  for i in 1..<FinderReservationFolders.limit / 2 {
    #expect(relocate("A\(i)", to: "B\(i)", on: volume))
  }
  #expect(history.identity("First/Inside", on: volume) == initial)
  let last = history.identity("Last", on: volume)
  #expect(relocate("Last", to: "Here", on: volume))
  #expect(history.identity("First/Inside", on: volume) != initial)
  #expect(history.identity("Here", on: volume) == last)
  #expect(history.identity("Last", on: volume) != last)
}

@Test func finderReservationReadsTheOlderReceiptOnlyAtTheOriginalPath() throws {
  let root = reservationScratch()
  defer { try? FileManager.default.removeItem(at: root) }
  let p = Profile()
  try Journal.prepareDirectory(for: p.id, base: root)
  let key = SymmetricKey(size: .bits256)
  let result = key.withUnsafeBytes {
    setxattr(root.path, FinderReservations.attribute, $0.baseAddress, $0.count, 0, XATTR_CREATE)
  }
  try #require(result == 0)
  let viewer = FinderReservations(profile: p, root: root)
  let id = UUID()
  let target = EditSession.diskTarget(p) + (p.allowPlain ? "/plain" : "/secure")
  let raw = ["Mountly/Finder/empty/1", target, "Old", id.uuidString].joined(separator: "\0")
  let proof = HMAC<SHA256>.authenticationCode(for: Data(raw.utf8), using: key)
  let markers = [Entry(name: FinderReservations.name(id, proof: Data(proof)))]
  #expect(viewer.visible(markers, in: "Old").isEmpty)
  viewer.relocated("Old", to: "New")
  #expect(viewer.visible(markers, in: "New") == markers)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_RESERVATION_SCALE"] == "1"))
func finderReservationFullDirectoryMap() throws {
  let root = reservationScratch()
  defer { try? FileManager.default.removeItem(at: root) }
  let profile = Profile()
  try Journal.prepareDirectory(for: profile.id, base: root)
  let viewer = FinderReservations(profile: profile, root: root)
  let file = try emptyReceipt(viewer, in: "Folder0/Dir/Proposal.rtfd")
  func measure(_ folder: String, title: String) throws {
    var issued = 0
    let id = UUID()
    let start = ContinuousClock.now
    for _ in 0..<1000 {
      if viewer.issue(id, directory: folder) != nil { issued += 1 }
    }
    let interval = start.duration(to: .now)
    try #require(issued == 1000)
    print("RESERVATION", title, "1k", interval)
  }
  try measure("Folder0/Dir/Proposal.rtfd", title: "fresh")
  for number in 0..<FinderReservationFolders.limit / 2 {
    viewer.relocated("Folder\(number)", to: "Target\(number)")
  }
  let bytes = getxattr(root.path, FinderReservationFolders.attribute, nil, 0, 0, 0)
  #expect(bytes == 32 + FinderReservationFolders.limit * 64)
  let target = "Target0/Dir/Proposal.rtfd"
  #expect(viewer.visible([file], in: target).isEmpty)
  try measure(target, title: "full")
  viewer.relocated("Overflow", to: "New")
  #expect(viewer.visible([file], in: target) == [file])
}
