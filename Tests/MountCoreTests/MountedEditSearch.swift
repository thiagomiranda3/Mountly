import CryptoKit
import Foundation
import Testing

@testable import MountCore

/// The fixture closes its listener after the last listing response.
func mountedEditSearch(_ profile: Profile, count: Int) async throws {
  var p = profile
  p.localEdits = true
  p.readOnly = false
  p.recordActivity = false
  let fm = FileManager.default
  let scratch = fm.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
  let storage = try Storage(
    Account(p, secret: "fixture-only"), cache: BlockCache(root: scratch.appending(path: "cache")))
  let disk = try await Bridge.editing(
    storage, base: scratch.appending(path: "disks"), journals: scratch.appending(path: "logs"))
  let session = try #require(disk.edits)
  let point = try await Mount.attach(disk, base: scratch.appending(path: "volumes"))
  var failure: Error?
  do {
    storage.resetSession()
    let before = await storage.statistics()
    try #require(!before.connected && before.bytes == 0)
    let root = try await session.rootURL()
    if count >= 1024 {
      try #require(disk.image?.isHFS == true && disk.image?.container == nil)
      try #require(Mount.samePoint(root, point))
    }
    let subfolder = root.appending(path: "São Paulo")
    try fm.createDirectory(at: subfolder, withIntermediateDirectories: false)
    let original = subfolder.appending(path: "Anteprojeto.txt")
    let renamed = subfolder.appending(path: "Revisão.txt")
    let draft = Data("unpublished local work".utf8)
    try draft.write(to: original, options: .withoutOverwriting)
    let old = try #require(try await session.searchDisk("anteprojeto").rows.first)
    try fm.moveItem(at: original, to: renamed)
    await #expect(throws: Failure.self) { _ = try await session.localURL(for: old) }
    #if DEBUG
      try await checkSearchResponsiveness(session)
      try await checkReviewResponsiveness(session)
    #endif

    let baseline = try ProcessSample()
    let started = ContinuousClock.now
    let lastOffset = ((count - 1) / EditSearchPage.limit) * EditSearchPage.limit
    let last = try await session.searchDisk(
      "", skip: lastOffset, filter: .init(.files, fileExtension: ".BIN"))
    let paged = ContinuousClock.now
    #expect(!last.more && last.rows.count == count - lastOffset)
    let result = try await session.searchDisk("SAO PAULO/revisao")
    let found = ContinuousClock.now
    let end = try ProcessSample()
    try #require(result.rows.count == 1)
    let hit = result.rows[0]
    #expect(hit.path == "São Paulo/Revisão.txt")
    let local = try await session.localURL(for: hit)
    #expect(local.path == renamed.path)
    #expect(try Data(contentsOf: local) == draft)
    #expect(try await session.searchDisk("anteprojeto").rows.isEmpty)
    let localDrafts = try await session.searchDisk("", filter: .init(.files, fileExtension: "TXT"))
    #expect(localDrafts.rows.map(\.path) == ["São Paulo/Revisão.txt"])
    let subfolders = try await session.searchDisk("sao paulo", filter: .init(.folders))
    #expect(subfolders.rows.map(\.path) == ["São Paulo"])
    let reviewStart = ContinuousClock.now
    let resources = try ProcessSample()
    let preview = try await session.previewChanges()
    let reviewTime = ContinuousClock.now - reviewStart
    let sampled = try ProcessSample()
    let rows = preview.count
    try #require(rows == 1)
    try #require(preview[0].path == hit.path)
    #expect(
      preview[0].isNew && preview[0].reviewedContent == nil && preview[0].reviewedAttributes == nil)
    print(
      "EDIT_REVIEW count", count, "time", reviewTime, "cpu_us", sampled.cpu - resources.cpu,
      "footprint_delta", Int64(sampled.memory) - Int64(resources.memory),
      "peak_rss_delta", sampled.peak - resources.peak)
    #if DEBUG
      if count >= 128 { try await checkEditWithMatchingStamp(session, root: root) }
    #endif
    let after = await storage.statistics()
    #expect(!after.connected && before.requests == after.requests && before.bytes == after.bytes)
    print(
      "EDIT_SEARCH count", count, "page", paged - started, "path", found - paged,
      "cpu_us", end.cpu - baseline.cpu, "footprint_delta",
      Int64(end.memory) - Int64(baseline.memory),
      "peak_rss_delta", end.peak - baseline.peak, "requests", after.requests - before.requests,
      "bytes", after.bytes - before.bytes)
    print("PASS offline edit search", count)
  } catch { failure = error }
  try await Mount.ejectImage(point, owner: disk)
  try await session.sealAfterEjection(point)
  disk.stop()
  try fm.removeItem(at: scratch)
  if let failure { throw failure }
}

#if DEBUG
  private func checkEditWithMatchingStamp(_ session: EditSession, root: URL) async throws {
    let path = "k-0000000.bin"
    let url = root.appending(path: path, directoryHint: .notDirectory)
    var initial = stat()
    try #require(lstat(url.path, &initial) == 0 && initial.st_size == 1)
    let data = Data([0x7a])
    // Replace the synthetic file without fetching its original from S3.
    try data.write(to: url, options: .atomic)
    let date = Date(timeIntervalSince1970: Double(initial.st_mtimespec.tv_sec))
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    var updated = stat()
    try #require(lstat(url.path, &updated) == 0)
    try #require(EditSession.Stamp(updated) == EditSession.Stamp(initial))
    let visible = await session.visiblePath(path)
    try session.drafts.register([visible])
    let event = try #require(session.drafts.paths[visible])
    let preview = try await session.previewChanges()
    let changed = try #require(preview.first { $0.path == path })
    #expect(!changed.isNew && changed.reviewedContent == nil)
    let bound = try await session.bindForReview([changed])
    #expect(bound.first?.reviewedContent == Data(SHA256.hash(data: data)))
    #expect(session.drafts.paths[visible] == event)
    #expect(try Data(contentsOf: url) == data)
    print("PASS same size and date, late edit retained and checked before approval")
  }

  private func checkReviewResponsiveness(_ session: EditSession) async throws {
    let path = "São Paulo/Revisão.txt"
    let start = ContinuousClock.now
    let reference = try await session.review(metadataOnly: true)
    print("EDIT_REVIEW metadata", ContinuousClock.now - start, "candidates", reference.count)
    let rows = reference.count
    try #require(rows == 1)
    try #require(reference[0].path == path)
    let gate = StalledIO()
    defer { gate.release() }
    let (entered, signal) = AsyncStream<Void>.makeStream()
    await session.onNextReviewScan { _ in
      signal.yield()
      signal.finish()
      guard gate.hold() else { throw Failure("Review blocked a search on the same edit disk") }
    }
    let review = Task {
      defer { signal.finish() }
      return try await session.previewChanges()
    }
    for await _ in entered { break }
    let began = ContinuousClock.now
    gate.request()
    let hit = try #require(try await session.searchDisk("revisao").rows.first)
    #expect(try await session.localURL(for: hit).lastPathComponent == "Revisão.txt")
    let single = try await session.review(only: path, metadataOnly: true)
    gate.release()
    print("EDIT_REVIEW concurrent search and single review", ContinuousClock.now - began)
    #expect(single.map(\.path) == [path])
    let reviewed = try await review.value
    #expect(reviewed.map(\.path) == reference.map(\.path))
    #expect(reviewed.allSatisfy { $0.reviewedContent == nil && $0.reviewedAttributes == nil })
    print("PASS search and single review while a disk review is paused")

    let visible = await session.visiblePath(path)
    try session.drafts.register([visible])
    let initial = try #require(session.drafts.paths[visible])
    await session.onNextReviewScan { _ in try session.drafts.register([visible]) }
    await #expect(throws: Failure.self) { _ = try await session.previewChanges() }
    let later = try #require(session.drafts.paths[visible])
    #expect(initial != later)

    await session.onNextReviewScan { _ in withUnsafeCurrentTask { $0?.cancel() } }
    let cancelled = Task { try await session.previewChanges() }
    await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
    let fresh = try await session.previewChanges()
    #expect(fresh.map(\.path) == reference.map(\.path))
    #expect(session.drafts.paths[visible] == later)
    print("PASS late draft invalidates metadata, cancelled and retried without losing the event")
  }

  /// Hold a directory descriptor open while the same edit session reviews
  /// an unpublished file. The review must complete before releasing the walk.
  private func checkSearchResponsiveness(_ session: EditSession) async throws {
    let gate = StalledIO()
    defer { gate.release() }
    let (started, signal) = AsyncStream<Void>.makeStream()
    let listing = Task {
      defer { signal.finish() }
      return try await EditSearchLocation.$visiting.withValue({ path in
        guard path.isEmpty else { return }
        signal.yield()
        signal.finish()
        guard gate.hold() else { throw Failure("Directory search blocked review") }
      }) { try await session.searchDisk("revisao") }
    }
    for await _ in started { break }
    gate.request()
    let path = "São Paulo/Revisão.txt"
    let review = try await session.review(only: path, metadataOnly: true)
    #expect(review.map(\.path) == [path])
    listing.cancel()
    gate.release()
    await #expect(throws: CancellationError.self) { _ = try await listing.value }
    print("PASS edit review while search is paused, cancellation and retry")
  }
#endif
