import Foundation
import Testing

@testable import MountCore

private func cacheFixture(_ operation: (URL, BlockCache) throws -> Void) throws {
  let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: root) }
  let cache = BlockCache(root: root)
  cache.configure(bytes: 1 << 20)
  try operation(root, cache)
}

@Test func purgePreservesUnrelatedHexNamesAndReplacedBlocks() throws {
  let fm = FileManager.default
  let bytes = Data(repeating: 0x33, count: 4096)
  let unrelated = Data(repeating: 0x52, count: bytes.count + 32)
  for cold in [false, true] {
    for change in ["replace", "content", "link", "unknown", "symbolic"] {
      try cacheFixture { root, cache in
        let name = String(repeating: "c", count: 64)
        let slot = root.appendingPathComponent(name)
        let other = root.appendingPathComponent("unrelated")
        try unrelated.write(to: other)
        if change != "unknown" { cache.put(bytes, for: name) }
        if change == "replace" {
          try unrelated.write(to: slot, options: .atomic)
        } else if change == "link" || change == "symbolic" {
          try fm.removeItem(at: slot)
          if change == "link" {
            try fm.linkItem(at: other, to: slot)
          } else {
            try fm.createSymbolicLink(at: slot, withDestinationURL: other)
          }
        } else {
          try unrelated.write(to: slot)
        }
        let reader = cold ? BlockCache(root: root) : cache
        reader.configure(bytes: 1 << 20)
        #expect(reader.get(name, count: bytes.count) == nil)
        reader.put(bytes, for: name)
        reader.purge()
        #expect((try? Data(contentsOf: slot)) == unrelated, "\(change) cold=\(cold)")
        #expect(try Data(contentsOf: other) == unrelated)
        #expect(reader.byteCount == 0)
      }
    }
  }
}

@Test func cacheDoesNotFollowReplacementDirectory() throws {
  let fm = FileManager.default
  try cacheFixture { folder, cache in
    let key = String(repeating: "f", count: 64)
    let block = Data(repeating: 0x20, count: 4096)
    let other = folder.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: other, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: other) }
    let file = other.appendingPathComponent(key)
    let expected = Data(repeating: 0x42, count: 4128)
    try expected.write(to: file)
    cache.put(block, for: key)
    let moved = other.appendingPathComponent("original")
    try fm.moveItem(at: folder, to: moved)
    try fm.createSymbolicLink(at: folder, withDestinationURL: other)
    cache.put(block, for: key)
    cache.purge()
    #expect((try? Data(contentsOf: file)) == expected)
    #expect(fm.fileExists(atPath: moved.appendingPathComponent(key).path))
  }
}

@Test func cacheTicketCannotRepopulateClearedOrReconfiguredDisk() throws {
  try cacheFixture { _, cache in
    let old = try #require(cache.ticket)
    let block = Data(repeating: 19, count: 4096)
    let key = String(repeating: "5", count: 64)
    cache.put(block, for: key, ticket: old)
    #expect(cache.get(key, count: 4096, ticket: old) == block)
    #expect(cache.purge())
    let next = try #require(cache.ticket)
    #expect(next != old)
    cache.put(block, for: key, ticket: old)
    #expect(cache.byteCount == 0)
    cache.configure(bytes: 0)
    #expect(cache.ticket == nil)
    cache.configure(bytes: 1 << 20)
    cache.put(block, for: key, ticket: next)
    #expect(cache.byteCount == 0)
    let current = try #require(cache.ticket)
    cache.put(block, for: key, ticket: current)
    #expect(cache.get(key, count: 4096, ticket: next) == nil)
    #expect(cache.get(key, count: 4096, ticket: current) == block)
  }
}

@Test func emptyCachePurgeDoesNotCreateOrRequireADirectory() {
  let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let cache = BlockCache(root: root)
  #expect(cache.purge())
  #expect(!FileManager.default.fileExists(atPath: root.path))
  #expect(cache.ticket == nil)
}
