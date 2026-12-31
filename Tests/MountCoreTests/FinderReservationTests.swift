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
