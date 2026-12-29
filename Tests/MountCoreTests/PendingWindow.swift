import Foundation
import Testing

@testable import MountCore

@Test func pendingWindowMatchesCompleteOrderAtBothEnds() throws {
  typealias Item = PendingWindow.Item
  let width = PendingPage.limit
  for count in [0, 1, 2, 11, 12, 13, 18, 23, 24, 25, 35, 36, 48, 49, 73, 245, 521] {
    let input = (0..<count).map { i in
      Item(
        name: "Item-\(i)", created: Date(timeIntervalSince1970: Double(i % 7)),
        directory: !i.isMultiple(of: 9))
    }
    let ordered = input.sorted { a, b in
      a.created != b.created ? a.created > b.created : a.name < b.name
    }
    let last = max(0, count - 1) / width
    for page in [Int.min, Int.max] + Array(0...last) {
      let index = min(max(0, page), last)
      let matches = ordered.dropFirst(index * width).prefix(width)
      for items in [input, ordered, Array(ordered.reversed())] {
        var window = PendingWindow(total: count, index: page, limit: width)
        for item in items { window.insert(item) }
        let selected = try window.take()
        #expect(window.index == index)
        #expect(selected.map(\.name) == matches.map(\.name))
        #expect(selected.map(\.directory) == matches.map(\.directory))
      }
    }
  }
}

@Test func pendingWindowKeepsHiddenAndUnusualItemsInCreationOrder() async throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: root) }
  let id = UUID()
  try Journal.prepareDirectory(for: id, base: root)
  let directory = root.appendingPathComponent(id.uuidString)
  let metadata = directory.appendingPathComponent(".DS_Store")
  let names = (0..<73).map { "\($0)-edição-🌱" } + [".oculto", ".sistema", "teste %2F"]
  for name in names {
    try fm.createDirectory(
      at: directory.appendingPathComponent(name), withIntermediateDirectories: false)
  }
  try Data("finder".utf8).write(to: metadata)
  let odd = directory.appendingPathComponent("unknown")
  try Data("local".utf8).write(to: odd)
  let folders = try Journal.pending(id, base: root, includeDates: true)
  var reference = [(String, Date)]()
  for folder in folders {
    let values = try folder.resourceValues(forKeys: [.creationDateKey])
    reference.append((folder.lastPathComponent, values.creationDate ?? .distantPast))
  }
  reference.sort { a, b in
    if a.1 != b.1 { return a.1 > b.1 }
    return a.0 < b.0
  }
  #expect(reference.count == names.count + 1)
  var seen = [String]()
  for index in 0...((reference.count - 1) / PendingPage.limit) {
    let page = try await PendingPage.load(id: id, profile: nil, index: index, base: root)
    #expect(page.rows.allSatisfy { !$0.canSend && $0.warn })
    seen += page.rows.map { $0.id.lastPathComponent }
  }
  #expect(seen == reference.map { $0.0 })
  try fm.removeItem(at: metadata)
  try fm.createSymbolicLink(at: metadata, withDestinationURL: odd)
  let link = try Journal.page(id, index: 0, limit: 100, base: root)
  #expect(link.total == names.count + 2)
  #expect(link.rows.contains { $0.lastPathComponent == ".DS_Store" })
  try fm.removeItem(at: metadata)
  try fm.createDirectory(at: metadata, withIntermediateDirectories: false)
  let disguised = try Journal.page(id, index: Int.max, limit: 100, base: root)
  #expect(disguised.rows.contains { $0.lastPathComponent == ".DS_Store" && $0.hasDirectoryPath })
  #expect(try Data(contentsOf: odd) == Data("local".utf8))
}
