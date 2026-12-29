import Foundation
import Testing

@testable import MountCore

@Test func concurrentListingObeysTTLAndOverlappingInvalidations() throws {
  let cache = DirectoryCache()
  let name = "Cafe\u{301}"
  let values = [Entry(name: name, size: 37), Entry(name: "next", size: 2)]
  _ = cache.insert(values, for: "folder")
  let first = try #require(cache["folder"])
  let ttl = Duration.seconds(3)
  let seen = try #require(
    cache.recent("folder", ttl: ttl, concurrent: true, now: first.date + .milliseconds(2999)))
  let i = try #require(seen.index["Café"])
  #expect(seen.entries[i].name.utf8.elementsEqual(name.utf8))
  #expect(cache.recent("folder", ttl: ttl, concurrent: true, now: first.date + ttl) == nil)
  cache.willClear()
  cache.willClear()
  cache.setVerifier(1234, for: "folder")
  #expect(cache["folder"]?.verifier == 1234)
  #expect(seen.verifier == nil)
  #expect(cache.recent("folder", ttl: ttl, concurrent: true) == nil)
  cache.removeAll()
  _ = cache.insert([Entry(name: "unconfirmed")], for: "folder")
  #expect(cache.recent("folder", ttl: ttl, concurrent: true) == nil)
  cache.removeAll(scheduled: true)
  _ = cache.insert([Entry(name: "also stale")], for: "folder")
  #expect(cache.recent("folder", ttl: ttl, concurrent: true) == nil)
  cache.removeAll(scheduled: true)
  #expect(cache["folder"] == nil)
  _ = cache.insert([Entry(name: "new")], for: "folder")
  #expect(cache.recent("folder", ttl: ttl, concurrent: true)?.entries.first?.name == "new")
  #expect(cache.totals.hits == 2)
  #expect(seen.entries == values)
}

@Test func directoryCacheRetainsItsBounds() {
  let cache = DirectoryCache()
  for i in 0..<70 {
    _ = cache.insert([Entry(name: "a")], for: String(i))
  }
  #expect(cache.totals.entries == 64)
  #expect(cache["69"] != nil)
  #expect(cache["0"] == nil)
  let files = (0..<25_001).map { Entry(name: String($0)) }
  _ = cache.insert(files, for: "large")
  _ = cache.insert(files, for: "other")
  #expect(cache["large"] == nil)
  #expect(cache["other"]?.entries.count == files.count)
  #expect(cache.totals.entries <= 25_001 + 63)
  _ = cache.insert(Array(files.prefix(25_000)), for: "full")
  #expect(cache.totals.entries <= 50_001)
  _ = cache.insert(Array(files.prefix(20)), for: "small")
  #expect(cache["full"] == nil)
  #expect(cache["small"]?.entries.count == 20)
}

@Test func directoryCachePublishesWholeIndexes() async {
  let cache = DirectoryCache()
  let valid = await withTaskGroup(of: Bool.self) { group in
    group.addTask {
      for iteration in 0..<240 {
        let rows = (0..<32).map { Entry(name: "\(iteration)-\($0)") }
        _ = cache.insert(rows, for: "")
        if iteration.isMultiple(of: 3) { cache.removeAll() }
        await Task.yield()
      }
      return true
    }
    for _ in 0..<4 {
      group.addTask {
        for _ in 0..<480 {
          await Task.yield()
          guard let folder = cache.recent("", ttl: .seconds(60), concurrent: true) else { continue }
          guard folder.entries.count == 32 && folder.index.count == 32 else { return false }
          for (i, item) in folder.entries.enumerated() where folder.index[item.name] != i {
            return false
          }
        }
        return true
      }
    }
    var consistent = true
    for await ok in group { if !ok { consistent = false } }
    return consistent
  }
  #expect(valid)
}
