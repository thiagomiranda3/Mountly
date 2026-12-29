import BadgeKit
import CryptoKit
import Foundation
import Testing

@testable import MountCore

@Test func finderMarksHaveExactScopeAndConservativePriority() {
  let a = "Pasta/café"
  let b = "Pasta/cafe\u{301}"
  var hints = FinderMarks()
  hints[a] = .offline
  hints[a] = .transfer
  hints[a] = .pending
  #expect(hints[b] == .none)
  #expect(hints[a] == .transfer)
  hints[a] = .failure
  hints[a] = .offline
  #expect(hints[a] == .failure)
  hints[a] = .conflict
  hints[a] = .failure
  #expect(hints[a] == .conflict)
  #expect(hints["Outra/café"] == .none)
  let activity = ReadActivity()
  activity.failed(a, error: Failure("Unavailable", 503))
  #expect(activity.interruption?.matches(a) == true)
  #expect(activity.interruption?.matches(b) == false)
  #expect(activity.interruption?.matches("Outra/café") == false)
  activity.failed("Outra/café", error: Failure("Unavailable", 503))
  #expect(activity.interruption?.matches(a) == false)
  #expect(activity.interruption?.matches("Outra/café") == true)
  activity.failed(nil, error: Failure("redacted", 404))
  #expect(activity.interruption?.matches("Outra/café") == false)
}

@Test func finderVolumeNamesAndFilesSplitOnUTF8Separators() throws {
  let folder = URL(filePath: "/tmp/Volumes", directoryHint: .isDirectory)
  for leaf in ["\u{301}cafe", "\u{FE0F}foto", "\u{200D}x", "cafe\u{301}"] {
    let path = "Demo/" + leaf
    let url = folder.appendingPathComponent(path, isDirectory: false)
    let result = try #require(FinderRoots.location(url, to: folder))
    #expect(result.volume == "Demo")
    #expect(result.path.utf8.elementsEqual(leaf.utf8))
    #expect(!FinderRoots.validVolume(path))
    #expect(FinderRoots.validVolume(leaf))
  }
  let base = try #require(
    FinderRoots.location(folder.appendingPathComponent("Demo", isDirectory: true), to: folder))
  #expect(base.volume == "Demo" && base.path.isEmpty)
  #expect(!FinderRoots.validVolume(String(repeating: "á", count: 128)))
}

@Test func finderScrollingKeepsByteOrderAndClearsEvictedBadges() throws {
  var view = IndicatorWindow()
  var expected = [Data]()
  var visible = Set<Data>()
  var bytes = 0
  for i in 0..<8192 {
    let folder = i.isMultiple(of: 2) ? "café/" : "cafe\u{301}/"
    let size = (i / 512).isMultiple(of: 2) ? 8 : (i * 193) % 3900
    let path = folder + String(repeating: "x", count: size) + String(i / 2)
    let key = Data(path.utf8)
    var clear = [Data]()
    while expected.count == VisibleItems.limit || bytes + key.count > VisibleItems.bytes {
      let old = expected.removeFirst()
      if visible.remove(old) != nil { clear.append(old) }
      bytes -= old.count
    }
    bytes += key.count
    expected.append(key)
    let removed = view.request(path).map { Data($0.utf8) }
    if removed != clear {
      Issue.record("Eviction order changed at \(i)")
      return
    }
    if i.isMultiple(of: 113) || i == 8191 {
      #expect(view.retainedPathBytes == bytes)
      let state = view.snapshot()
      #expect(state.paths.map { Data($0.utf8) } == expected)
      let reply = try #require(state.response(Array(repeating: .transfer, count: expected.count)))
      #expect(view.update(reply).count == expected.count - visible.count)
      visible = Set(expected)
      #expect(view.request(path).isEmpty)
      #expect(!view.pending)
    }
  }
  view.leave("café")
  expected.removeAll { $0.starts(with: "café/".utf8) }
  #expect(view.snapshot().paths.map { Data($0.utf8) } == expected)
  #expect(view.reset().map { Data($0.utf8) } == expected)
}

@Test func finderIndicatorValidationMatchesTheByteReference() {
  func reference(_ path: String) -> Bool {
    let parts = path.utf8.split(separator: 47, omittingEmptySubsequences: false)
    return (1...4096).contains(path.utf8.count) && parts.count <= 128 && !path.utf8.contains(0)
      && parts.allSatisfy {
        !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8)
      }
  }
  let words = [
    "", ".", "..", "...", "a", "a.", ".a", "\u{301}", "..\u{301}", "/a", "x/", "a\0b", "東京", "é",
  ]
  for a in words {
    for b in words {
      for c in words {
        let path = a + "/" + b + "/" + c
        #expect(VisibleItems.valid(path) == reference(path))
      }
    }
  }
  for n in [127, 128, 129, 4095, 4096, 4097] {
    for path in [
      Array(repeating: "x", count: n).joined(separator: "/"), String(repeating: "z", count: n),
    ] {
      #expect(VisibleItems.valid(path) == reference(path))
    }
  }
}

@Test func finderIndicatorEnvelopeRejectsUnsafeOrUnboundedQueries() throws {
  for path in [
    "", ".", "..", ".//", "a/../b", "/a", "a//b", "a/.", "a/", "a/\0a",
    String(repeating: "a/", count: 128) + "b", String(repeating: "a", count: 4097),
  ] {
    #expect(!VisibleItems.valid(path))
    let forged = try PropertyListEncoder().encode(VisibleItems([path]))
    #expect(VisibleItems.decode(forged) == nil)
  }
  let selection = VisibleItems(["a", "Pasta/café", "Pasta/cafe\u{301}"])
  let encoded = try #require(selection.encode())
  let restored = try #require(VisibleItems.decode(encoded))
  #expect(restored.id == selection.id)
  #expect(restored.paths.map { Data($0.utf8) } == selection.paths.map { Data($0.utf8) })
  #expect(VisibleItems(["a", "a"]).encode() == nil)
  #expect(VisibleItems((0...256).map(String.init)).encode() == nil)
  #expect(
    VisibleItems((0...18).map { String($0) + String(repeating: "x", count: 4000) }).encode() == nil)
  #expect(VisibleItems.decode(Data(count: 512 << 10)) == nil)
  #expect(selection.response([.offline]) == nil)
  #expect(selection.read(Data(count: 8193)) == nil)
  let root = URL(filePath: "/Users/test/Volumes", directoryHint: .isDirectory)
  #expect(FinderRoots.relative(root, to: root) == nil)
  #expect(FinderRoots.relative(URL(filePath: "/Users/test/Volumes2/Disk"), to: root) == nil)
  #expect(
    FinderRoots.relative(URL(string: "file://server/Users/test/Volumes/Disk")!, to: root) == nil)
  #expect(
    FinderRoots.relative(URL(filePath: "/Users/test/Volumes/Disk/Photos/1"), to: root)
      == "Disk/Photos/1")
}

@Test func finderWindowsIgnoreOldResponsesAndBoundScrollMemory() throws {
  var visible = IndicatorWindow()
  #expect(visible.request("Photo/1").isEmpty)
  _ = visible.request("Photos/2")
  let first = visible.snapshot()
  let old = try #require(first.response([.pending, .offline]))
  #expect(visible.update(old).count == 2)
  #expect(visible.update(old).isEmpty)
  visible.leave("Photo")
  #expect(visible.count == 1)
  #expect(visible.mark("Photo/1") == nil)
  #expect(visible.mark("Photos/2") == .offline)
  #expect(visible.update(old).isEmpty)
  _ = visible.request("Photo/1")
  let new = visible.snapshot()
  #expect(visible.update(old).isEmpty)
  let current = try #require(new.response([.conflict, .failure]))
  #expect(visible.update(current).count == 2)
  #expect(Set(visible.reset()) == ["Photo/1", "Photos/2"])
  #expect(visible.update(current).isEmpty)
  #expect(visible.mark("Photos/2") == FinderMark.none)
  for i in 0..<12_000 { _ = visible.request("Photos/\(i)") }
  #expect(visible.count == 256)
  #expect(visible.mark("Photos/1") == nil)
  let many = visible.snapshot()
  #expect(many.encode() != nil)
  _ = visible.update(try #require(many.response(Array(repeating: .transfer, count: 256))))
  #expect(visible.request("Photos/12001").count == 1)
  visible.leave("")
  #expect(visible.count == 0)
  for i in 0...32 { _ = visible.request(String(i) + String(repeating: "x", count: 4000)) }
  #expect(visible.count == 16)
  #expect(visible.snapshot().encode() != nil)
}

@Test func finderParentClosurePreservesOtherObservedWindows() throws {
  var view = IndicatorWindow()
  view.enter("")
  view.enter("Docs")
  view.enter("Docs/Contracts")
  for path in ["a", "Docs/folder", "Docs/Contracts/1"] { _ = view.request(path) }
  let request = view.snapshot()
  let bytes = try #require(request.response([.pending, .failure, .conflict]))
  #expect(view.update(bytes).count == 3)
  view.leave("Docs")
  #expect(view.mark("Docs/folder") == nil)
  #expect(view.mark("Docs/Contracts/1") == .conflict)
  view.leave("")
  #expect(view.count == 1)
  #expect(view.mark("Docs/Contracts/1") == .conflict)
  view.leave("Docs/Contracts")
  #expect(view.count == 0)
}

@Test func finderPathMappingSkipsNetworkPagesAndExternalFolders() async throws {
  var p = Profile()
  p.name = "Fixture"
  p.kind = .demo
  p.readOnly = true
  let storage = try Storage(Account(p))
  let bridge = try Bridge(storage)
  defer { bridge.stop() }
  #expect(bridge.indicatorPath("Docs/0001.txt") == "Docs/0001.txt")
  #expect(bridge.indicatorPath("Docs/" + bridge.pages.name(0, 9999) + "/1") == nil)
  #expect(bridge.indicatorPath("../Docs") == nil)
  #expect(bridge.indicatorPath("Docs//1") == nil)
  #expect(await storage.statistics().requests == 0)
}

@Test func finderLargeRootUsesDiskNamesForDraftsAndRemoteNamesForStatus() async throws {
  var profile = Profile()
  profile.name = "Fixture"
  profile.kind = .demo
  profile.readOnly = true
  let storage = try Storage(Account(profile))
  let image = try await LocalImage.build(storage)
  let data = try PropertyListEncoder().encode(image)
  var record = try #require(
    PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
  // Only the resolver is tested. No volume is attached to this modified fixture.
  record["container"] = "Arquivos"
  let nested = try PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0)
  let decoded = try PropertyListDecoder().decode(LocalImage.self, from: nested)
  let bridge = try Bridge(storage, image: decoded)
  defer { bridge.stop() }
  let before = await storage.statistics()
  #expect(bridge.draftKey("Docs/Carta") == "Arquivos/Docs/Carta")
  #expect(bridge.indicatorPath("Arquivos/Docs/Carta") == "Docs/Carta")
  #expect(bridge.indicatorPath("Arquivos") == nil)
  #expect(bridge.indicatorPath("Docs/Carta") == nil)
  #expect(bridge.indicatorPath("Arquivos/../Docs") == nil)
  #expect(await storage.statistics().requests == before.requests)
}

@Test func finderOfflineInventoryRejectsMissingTruncatedAndUnsealedFiles() throws {
  let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? FileManager.default.removeItem(at: root) }
  let source = root.appendingPathComponent("file")
  let dest = root.appendingPathComponent("saved")
  let data = Data(repeating: 5, count: OriginalIntegrity.blockSize + 7)
  let size = Int64(data.count)
  try data.write(to: source)
  #expect(!OriginalIntegrity.present(source, size: size))
  #expect(!OriginalIntegrity.present(dest, size: size))
  try OriginalIntegrity.install(
    source, as: dest, size: size, expected: Data(SHA256.hash(data: data)))
  #expect(OriginalIntegrity.present(dest, size: size))
  #expect(!OriginalIntegrity.present(dest, size: size + 1))
  let table = dest.appendingPathExtension("blocks")
  try Data([1]).write(to: table)
  #expect(!OriginalIntegrity.present(dest, size: size))
  try FileManager.default.removeItem(at: table)
  #expect(!OriginalIntegrity.present(dest, size: size))
}

@Test func finderIndicatorPackageHasMatchingPairedExecutables() throws {
  guard let path = ProcessInfo.processInfo.environment["MOUNTLY_INDICATOR_BUNDLE"] else { return }
  let app = URL(filePath: path, directoryHint: .isDirectory)
  let plugin = app.appendingPathComponent("Contents/PlugIns/MountlyFinder.appex", isDirectory: true)
  let host = try #require(IndicatorService.requirement(for: app, identifier: IndicatorService.app))
  let view = try #require(
    IndicatorService.requirement(for: plugin, identifier: IndicatorService.plugin))
  #expect(host != view)
  #expect(IndicatorService.requirement(for: plugin, identifier: IndicatorService.app) == nil)
  #expect(IndicatorService.requirement(for: app, identifier: IndicatorService.plugin) == nil)
  print("PASS host and Finder extension identifiers and executable hashes")
}
