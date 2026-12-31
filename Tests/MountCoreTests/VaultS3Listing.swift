import Foundation
import Testing

@testable import MountCore

struct VaultS3ListingTests {
  private let root = "Mountly-bc364319-bfb8-4519-91c9-1156235fa987"
  private let a = String(repeating: "a", count: 26)
  private let b = String(repeating: "b", count: 26)
  private let c = String(repeating: "c", count: 26)

  private func file(_ path: String, _ size: Int64 = 48, tag: String = "\"opaque\"") -> Entry {
    Entry(name: path, size: size, modified: Date(timeIntervalSince1970: 1_234_567), etag: tag)
  }

  @Test func checksEveryVersionAndImplicitAncestorAcrossPages() throws {
    var listing = try S3VaultListing(root, limit: 3)
    let prefix = root + "/" + a
    let expected: [String: S3BatchObservation] = [
      prefix + "/" + a: .file(file(a)), prefix + "/" + b: .file(file(b)),
      prefix + "/" + c: .marker(Data()),
    ]
    try listing.append([file(a + "/" + a), file(a + "/" + c + "/", 0)], next: "opaque+/")
    #expect(throws: Failure.self) { try listing.require(expected) }
    try listing.append([file(a + "/" + b)], next: "")
    try listing.require(expected)
    #expect(listing.parents == [prefix])
    #expect(listing.entries[prefix + "/" + c]?.directory == true)
    var changed = expected
    changed[prefix + "/" + a] = .file(file(a, tag: "\"other\""))
    #expect(throws: Failure.self) { try listing.require(changed) }
    changed[prefix + "/" + a] = .marker(Data())
    #expect(throws: Failure.self) { try listing.require(changed) }
    changed[prefix + "/" + a] = nil
    #expect(throws: Failure.self) { try listing.require(changed) }
    #expect(throws: Failure.self) { try listing.append([], next: "") }
  }

  @Test func neitherASecondSpellingNorAFileCanStandForTheRoot() throws {
    let listing = try S3VaultListing(root)
    let folder = Entry(name: root, directory: true)
    try listing.requireRoot(in: [folder, file("unrelated")])
    for rows in [
      [], [file(root)], [folder, folder], [folder, file(root.uppercased())],
      [Entry(name: root.lowercased(), directory: true)],
    ] {
      #expect(throws: Failure.self) { try listing.requireRoot(in: rows) }
    }
  }

  @Test func rejectsUnexpectedKeysAndMarkerChildrenInEitherOrder() throws {
    let child = file(a + "/" + b)
    for rows in [
      [file("")], [file("/" + a)], [file(a + "//" + b)], [file(a + "//", 0)],
      [file(a + "/")], [file(a, 0)], [file(a, -1)], [file(a.uppercased())],
      [file(a, tag: "weak")], [file("notes.txt")], [file(".DS_Store")], [child, child],
      [file(a), child], [child, file(a)], [child, file(a + "/", 0)],
      [file(a + "/", 0), child], [file(a), file(a + "/", 0)],
      [file(Array(repeating: a, count: 33).joined(separator: "/"))],
    ] {
      var tree = try S3VaultListing(root)
      #expect(throws: Failure.self) { try tree.append(rows, next: "") }
    }
  }

  @Test func incompletePagesAndRepeatedTokensAreNotEvidenceOfAbsence() throws {
    for what in ["token", "duplicate", "empty", "oversize", "unexpected", "beyond"] {
      var tree = try S3VaultListing(root, limit: 3)
      try tree.append([file(a)], next: "first")
      switch what {
      case "token": #expect(throws: Failure.self) { try tree.append([file(b)], next: "first") }
      case "duplicate": #expect(throws: Failure.self) { try tree.append([file(a)], next: "") }
      case "empty": #expect(throws: Failure.self) { try tree.append([], next: "other") }
      case "oversize":
        #expect(throws: Failure.self) {
          try tree.append([file(b)], next: String(repeating: "t", count: 8193))
        }
      case "unexpected":
        #expect(throws: Failure.self) {
          try tree.append([file(b), file(c), file(c + a)], next: "")
        }
      default:
        #expect(throws: Failure.self) { try tree.append([file(b), file(c)], next: "more") }
      }
    }
  }

  @Test func verifiesAnEntireNewBranchBeforeAllowingItsFirstWrite() throws {
    var tree = try S3VaultListing(root)
    try tree.append([file(a + "/" + b), file(c + "/", 0)], next: "")
    let known = root + "/" + a
    try tree.requireVacancy(known + "/" + c, under: known)
    try tree.requireVacancy(root + "/" + b + "/" + c, under: root)
    let bad = [
      (known + "/" + b, known),
      (known + "/" + b + "/" + c, known),
      (known + "/" + c, root),
      (root + "/" + b + "/" + c, root + "/" + b),
      (root + "/" + c + "/" + b, root),
      (root + "/" + c + "/" + a, root + "/" + c),
      (root + "-sibling/" + a, root),
      (known + "/" + b.uppercased(), known),
      (known + "/../" + b, known), (known + "//" + c, known),
    ]
    for (key, parent) in bad {
      #expect(throws: Failure.self) { try tree.requireVacancy(key, under: parent) }
    }
    let before: [String: S3BatchObservation] = [root + "/" + c: .marker(Data())]
    try tree.require(before, adding: known + "/" + b)
    #expect(throws: Failure.self) { try tree.require(before, adding: known + "/" + c) }
    #expect(throws: Failure.self) { try tree.require(before, adding: root + "/" + c) }
  }

  @Test func aRootMarkerIsVisibleToTheVaultVerifier() throws {
    let prefix = root + "/"
    let payload = Data(
      """
      <ListBucketResult><KeyCount>1</KeyCount><IsTruncated>false</IsTruncated>
      <Contents><Key>\(prefix)</Key><Size>0</Size></Contents></ListBucketResult>
      """.utf8)
    #expect(try Listing.s3(payload, prefix: prefix, flat: true).0.isEmpty)
    #expect(throws: Failure.self) {
      try Listing.s3(payload, prefix: prefix, flat: true, rejectPrefixMarker: true)
    }
  }
}
