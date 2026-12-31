import Foundation
import Testing

@testable import MountCore

@Test func finderDirectoryOriginalPositionsAndBoundedPages() throws {
  let files = (0..<6005).map { Entry(name: "file\($0)", size: 13) }
  let pages = FolderPages()
  for omitted in [Set<Int>(), [0, 1, 2001, 4004, 6004], Set(0..<1005), Set(0..<files.count)] {
    let positions = files.indices.filter { !omitted.contains($0) }
    let shown = FinderDirectory(entries: files, offsets: omitted.isEmpty ? nil : positions)
    let expected = positions.map { files[$0] }
    try #require(shown.count == expected.count)
    let bad = positions.enumerated().first { shown.position(of: $0.element) != $0.offset }
    #expect(bad == nil)
    #expect(omitted.allSatisfy { shown.position(of: $0) == nil })
    #expect(shown.position(of: -1) == nil)
    #expect(shown.position(of: files.count) == nil)
    #expect(shown.materialized == expected)
    let matches = try Storage.filtered(shown, query: "", skip: 1989)
    #expect(matches.entries == Array(expected.dropFirst(1989).prefix(60)))
    #expect(matches.total == positions.count)
    let children = pages.entries(shown)
    if positions.count <= FolderPages.limit {
      #expect(children == expected)
      #expect(throws: Failure.self) {
        try pages.page(pages.name(0, files.count), items: shown)
      }
    } else {
      #expect(children.allSatisfy { $0.directory })
      let all = try children.flatMap { try pages.page($0.name, items: shown) }
      #expect(all == expected)
      let index = Dictionary(uniqueKeysWithValues: files.enumerated().map { ($1.name, $0) })
      let indexed = FinderDirectory(entries: files, offsets: shown.offsets, names: index)
      for directory in [shown, indexed] {
        let second = try pages.page(children[1].name, items: directory)
        #expect(!second.containsName(expected[1999].name))
        #expect(second.containsName(expected[2000].name))
        #expect(second.containsName(expected[3999].name))
        #expect(!second.containsName(expected[4000].name))
        #expect(!second.containsName("unknown"))
        for original in omitted { #expect(!second.containsName(files[original].name)) }
      }
    }
  }
}

@Test func finderDirectoryCannotReuseOffsetsForAnUnrelatedListing() throws {
  let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
  defer { try? FileManager.default.removeItem(at: root) }
  let profile = Profile()
  try Journal.prepareDirectory(for: profile.id, base: root)
  let owner = FinderReservations(profile: profile, root: root)
  let path = "Café"
  let id = UUID()
  let proof = try #require(owner.issue(id, directory: path))
  let stamp = Entry(name: FinderReservations.name(id, proof: proof))
  let files = (0..<FolderPages.limit).map { Entry(name: "doc\($0)") }
  let first = [stamp] + files
  var second = first
  second[0].size = 4
  let cache = DirectoryCache()
  let pages = FolderPages(reservations: owner, cache: cache)
  _ = cache.insert(first, for: path)
  #expect(cache.largeListing(for: path, matching: second)?.finderIndex == nil)
  #expect(pages.visible(first, in: path).count == files.count)
  #expect(pages.visible(first, in: path.decomposedStringWithCanonicalMapping).count == first.count)
  #expect(pages.visible(first, in: path).count == files.count)
  // Another session can see the same immutable listing without the proof.
  let sibling = FinderReservations(profile: profile, root: root.appending(path: "another"))
  let unknown = FolderPages(reservations: sibling, cache: cache)
  #expect(unknown.visible(first, in: path).count == first.count)
  #expect(pages.visible(first, in: path).count == files.count)
  let original = try #require(cache.largeListing(for: path, matching: first)?.finderIndex)
  weak var refreshed: FinderDirectory.IndexCache?
  withExtendedLifetime(original) {
    #expect(pages.visible(second, in: path).materialized == second)
    // Refresh while a caller still holds the previous array.
    _ = cache.insert(second, for: path)
    #expect(cache.largeListing(for: path, matching: first)?.finderIndex == nil)
    #expect(pages.visible(first, in: path).materialized == files)
    let updated = pages.visible(second, in: path)
    #expect(updated.count == FolderPages.limit + 1 && updated.first == second.first)
    refreshed = cache.largeListing(for: path, matching: second)?.finderIndex
    #expect(refreshed !== original)
    #expect(updated.prefix(1).containsName(stamp.name))
    #expect(!updated.dropFirst().containsName(stamp.name))
    #expect(cache[path]?.entries == second)
  }
  #expect(refreshed != nil)
  cache.removeAll(idle: true)
  #expect(refreshed == nil)
  #expect(cache.totals.entries == 0)
}

@Test func finderDirectoryDoesNotSerializeConcurrentRefreshWithProjection() {
  let index = FinderDirectory.IndexCache()
  let owner = UUID()
  let first = index.offsets(mount: owner, path: "") {
    // Re-enter while the slow initial projection is still in flight.
    let other = index.offsets(mount: UUID(), path: "") { [1] }
    #expect(other == [1])
    return [2]
  }
  #expect(first == [2])
  let second = index.offsets(mount: owner, path: "") {
    Issue.record("The same page was rebuilt")
    return nil
  }
  #expect(second == first)
  _ = index.offsets(mount: owner, path: "a") { nil }
  let none = index.offsets(mount: owner, path: "a") {
    Issue.record("The same unfiltered result was scanned again")
    return [3]
  }
  #expect(none == nil)
}
