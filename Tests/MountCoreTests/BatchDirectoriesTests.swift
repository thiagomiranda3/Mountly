import Foundation
import Testing

@testable import MountCore

private func directory(_ name: String) -> Entry { Entry(name: name, directory: true) }

@Test func batchDirectoriesWalkEachParentOnlyOnce() throws {
  let root = [directory("Photos"), directory("Notes")]
  let photos = [directory("2026"), directory("2027"), Entry(name: "one")]
  let tree = [
    "": root, "Photos": photos, "Photos/2026": [Entry(name: "two")],
    "Photos/2027": [], "Notes": [Entry(name: "three")],
  ]
  let routes: [(String, String?, [String])] = [
    ("", nil, [""]),
    ("Photos/2026", nil, ["", "Photos", "Photos/2026"]),
    ("Photos/2026", "Photos/2027", ["", "Photos", "Photos/2026", "Photos/2027"]),
    ("Photos/2026", "Photos", ["", "Photos", "Photos/2026"]),
    ("Photos", "Photos/2026", ["", "Photos", "Photos/2026"]),
    ("", "Photos/2026", ["", "Photos", "Photos/2026"]),
    ("Photos/2026", "", ["", "Photos", "Photos/2026"]),
    ("Photos/2026", "Notes", ["", "Photos", "Photos/2026", "Notes"]),
  ]
  for (path, target, expected) in routes {
    let route = try BatchDirectories(path, copyTo: target)
    var calls = [String]()
    let listing = try route.read(check: {}) { key in
      calls.append(key)
      return try #require(tree[key])
    }
    #expect(calls == expected)
    #expect(listing.source == tree[path])
    #expect(listing.separate?.path == target)
    #expect(listing.separate?.entries == target.flatMap { tree[$0] })
  }
}

@Test func batchDirectoriesRequireAnUnambiguousPathAndStopOnCancellation() throws {
  for path in ["A", "a", "Ａ", "a/New", "A/../B", "A/", "A//B", "/A", ".hidden"] {
    #expect(throws: Failure.self) { try BatchDirectories("A", copyTo: path) }
  }
  let route = try BatchDirectories("A", copyTo: "B")
  for bad in [
    [directory("A")], [directory("A"), Entry(name: "B")],
    [directory("A"), directory("b")], [directory("A"), directory("B"), directory("Ｂ")],
    [directory("A"), directory("a"), directory("B")],
  ] {
    #expect(throws: Failure.self) {
      try route.read(check: {}) { $0.isEmpty ? bad : [] }
    }
  }
  var checks = 0
  var calls = 0
  let root = [directory("A"), directory("B")] + (0..<8192).map { Entry(name: "Item\($0)") }
  #expect(throws: CancellationError.self) {
    try route.read(check: {
      checks += 1
      if checks == 4 { throw CancellationError() }
    }) { _ in
      calls += 1
      return root
    }
  }
  #expect(calls == 1)
}

@Test func batchDirectoriesKeepIndependentNamesAndEditorMarkers() throws {
  let original = Entry(name: "Cafe\u{301}.docx", size: 11, etag: "\"first\"")
  let destination = Entry(name: original.name, size: 11, etag: "\"next\"")
  let same = BatchNameFolder.Pair(from: original, to: original.name)
  let pair = BatchNameFolder.Pair(from: original, to: "New.docx")
  let wrong = Entry(name: "ＣＡＦÉ.docx", size: 11, etag: "\"other\"")
  let sibling = Entry(name: "New.docx", directory: true)
  var profile = Profile()
  profile.kind = .s3
  profile.bucket = "mountly-test"
  profile.readOnly = false
  func validate(_ chosen: BatchNameFolder.Pair, _ source: [Entry], _ copies: [Entry]) throws {
    try BatchNameFolder.validate(
      [chosen], against: source, in: "Input", profile: profile,
      destination: ("Output", copies))
  }
  try validate(same, [original], [])
  try validate(pair, [original, sibling, Entry(name: "~$New.docx")], [original])
  #expect(throws: Failure.self) { try validate(same, [original], [wrong]) }
  #expect(throws: Failure.self) { try validate(pair, [original], [sibling]) }
  #expect(throws: Failure.self) { try validate(pair, [original, wrong], []) }
  #expect(throws: EditorSignal.self) {
    try validate(pair, [original, Entry(name: "~$Café.docx")], [])
  }
  #expect(throws: EditorSignal.self) {
    try validate(pair, [original], [Entry(name: ".~lock.New.docx#")])
  }
  typealias Proof = BatchNameRecord.Copies
  #expect(Proof(same, entries: [original]) == nil)
  #expect(Proof(same, entries: [original], separate: [])?.original == original)
  #expect(Proof(same, entries: [original], separate: [destination])?.duplicate == destination)
  #expect(Proof(same, entries: [original], separate: [wrong]) == nil)
  #expect(Proof(same, entries: [original], separate: [destination, wrong]) == nil)
  #expect(Proof(same, entries: [original, wrong], separate: [destination]) == nil)
  #expect(Proof(same, entries: [destination], separate: [original]) == nil)
}
