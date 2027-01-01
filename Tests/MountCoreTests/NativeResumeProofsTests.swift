import Foundation
import Testing

@testable import MountCore

@Test func nativeResumeProofsRefuseAmbiguousDatesWithoutBlockingNewRevisions() {
  let digest = Data(repeating: 1, count: 32)
  let changed = Data(repeating: 2, count: 32)
  let t = ContinuousClock.now
  let path = "Dossier/R\u{e9}sum\u{e9}"
  let file = Entry(name: "Résumé", size: 32, modified: Date(timeIntervalSince1970: 1900))
  var proofs = NativeResumeProofs()
  #expect(proofs.expected(path, entry: file, session: 1, now: t) == nil)
  proofs.observed(path, entry: file, session: 1, digest: digest, now: t)
  for _ in 0..<2 {
    #expect(proofs.expected(path, entry: file, session: 1, now: t) == digest)
    proofs.observed(path, entry: file, session: 1, digest: digest, now: t)
  }
  #expect(proofs.expected(path, entry: file, session: 2, now: t) == nil)
  #expect(
    proofs.expected(path.decomposedStringWithCanonicalMapping, entry: file, session: 1, now: t)
      == nil)
  #expect(proofs.expected(path, entry: file, session: 1, now: t + .seconds(600)) == nil)
  proofs.observed(path, entry: file, session: 1, digest: changed, now: t)
  #expect(proofs.expected(path, entry: file, session: 1, now: t) == nil)
  var revised = file
  revised.modified.addTimeInterval(0.2)
  proofs.observed(path, entry: revised, session: 1, digest: changed, now: t)
  #expect(proofs.expected(path, entry: revised, session: 1, now: t) == nil)
  revised.modified.addTimeInterval(1)
  proofs.observed(path, entry: revised, session: 1, digest: changed, now: t)
  #expect(proofs.expected(path, entry: revised, session: 1, now: t) == changed)
  proofs.observed(path, entry: file, session: 1, digest: digest, now: t)
  #expect(proofs.expected(path, entry: file, session: 1, now: t) == nil)
}

@Test func nativeResumeProofsAllowAReconfirmedByteIdenticalUpload() {
  let digest = Data(repeating: 9, count: 32)
  let original = Entry(name: "File", size: 48, etag: "\"original\"")
  var updated = original
  updated.modified.addTimeInterval(0.42)
  updated.etag = "\"changed\""
  var proofs = NativeResumeProofs()
  proofs.observed("File", entry: original, session: 1, digest: digest)
  #expect(proofs.expected("File", entry: updated, session: 1) == nil)
  proofs.observed("File", entry: updated, session: 1, digest: digest)
  #expect(proofs.expected("File", entry: updated, session: 1) == digest)
  #expect(proofs.expected("File", entry: original, session: 1) == nil)
}

@Test func nativeResumeProofsEvictionNeverApprovesDifferentBytes() {
  let digest = Data(repeating: 2, count: 32)
  let other = Data(repeating: 3, count: 32)
  let file = Entry(name: "File", size: 12)
  var proofs = NativeResumeProofs()
  for i in 0...140 {
    proofs.observed("\(i)/File", entry: file, session: 1, digest: digest)
  }
  #expect(proofs.expected("0/File", entry: file, session: 1) == nil)
  proofs.observed("0/File", entry: file, session: 1, digest: other)
  #expect(proofs.expected("0/File", entry: file, session: 1) == nil)
  #expect(proofs.expected("140/File", entry: file, session: 1) == digest)
}

@Test func nativeResumeAttributeWarningRequiresRecentUnambiguousEvidence() {
  let time = ContinuousClock.now
  let file = Entry(name: "._Budget", size: 512)
  let bytes = Data(repeating: 8, count: 32)
  var proofs = NativeResumeProofs()
  let path = "Team/._Budget"
  proofs.observed(path, entry: file, session: 5, digest: bytes, attributes: true, now: time)
  #expect(proofs.attributeDate(path, session: 5, now: time) == file.modified)
  #expect(proofs.attributeDate(path, session: 6, now: time) == nil)
  #expect(proofs.attributeDate("Other/._Budget", session: 5, now: time) == nil)
  #expect(proofs.attributeDate(path, session: 5, now: time + .seconds(600)) == nil)
  proofs.observed(path, entry: file, session: 5, digest: Data(repeating: 9, count: 32), now: time)
  #expect(proofs.attributeDate(path, session: 5, now: time) == nil)
}
