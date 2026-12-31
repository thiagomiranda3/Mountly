import Foundation
import Synchronization
import Testing

@testable import MountCore

@Test func reviewedS3ObjectProbeRequiresExactKeyAndIdentity() throws {
  let prefix = "dir/café"
  let size = "<Size>0</Size>"
  let modified = "<LastModified>2026-12-29T00:01:02.125Z</LastModified>"
  let tag = "<ETag>&quot;e&quot;</ETag>"
  let good = "<Contents><Key>dir/café</Key>\(size)\(modified)\(tag)</Contents>"
  func probe(_ text: String) throws -> Entry? {
    let xml =
      "<ListBucketResult><Prefix>\(prefix)</Prefix>" + text
      + "<IsTruncated>true</IsTruncated><NextContinuationToken>more</NextContinuationToken></ListBucketResult>"
    return try Listing.s3(
      Data(xml.utf8), prefix: prefix, requirePrefix: true, limit: 1, flat: true, exactObject: true
    ).0.first
  }
  let receipt = try #require(try probe(good))
  #expect(receipt.name == "café" && receipt.size == 0 && receipt.etag == "\"e\"")
  #expect(
    try probe(
      "<EncodingType>url</EncodingType>"
        + good.replacingOccurrences(
          of: "café", with: "caf%C3%A9")) == receipt)
  for invalid in [
    "", good + good, good.replacingOccurrences(of: prefix, with: "dir/cafe\u{301}"),
    good.replacingOccurrences(of: prefix, with: prefix + ".tmp"),
    good.replacingOccurrences(of: prefix, with: prefix + "/"),
    good.replacingOccurrences(of: prefix, with: prefix + "/file"),
    good.replacingOccurrences(of: tag, with: "<ETag>weak</ETag>"),
    good.replacingOccurrences(of: tag, with: ""),
    good.replacingOccurrences(of: modified, with: "<LastModified>invalid</LastModified>"),
    good.replacingOccurrences(of: size, with: ""),
    good.replacingOccurrences(of: tag, with: tag + tag),
    "<CommonPrefixes><Prefix>dir/café/</Prefix></CommonPrefixes>",
  ] {
    #expect(throws: Failure.self) { try probe(invalid) }
  }
}

@Test func reviewedUploadRejectsReplacementAndRedirectedParent() throws {
  let fm = FileManager.default
  let location = try #require(realpath(fm.temporaryDirectory.path, nil))
  defer { free(location) }
  let root = URL(fileURLWithFileSystemRepresentation: location, isDirectory: true, relativeTo: nil)
    .appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: root) }
  let folder = root.appendingPathComponent("Input")
  let alternative = root.appendingPathComponent("Moved")
  try fm.createDirectory(at: folder, withIntermediateDirectories: true)
  let original = folder.appendingPathComponent("file")
  let content = Data("same contents".utf8)
  try content.write(to: original)
  let approved = try ComparisonFolder.localEntry(original)
  let first = try UploadSnapshot(original, reviewed: approved)
  #expect(first.size == content.count)
  try fm.moveItem(at: folder, to: alternative)
  try fm.createSymbolicLink(at: folder, withDestinationURL: alternative)
  #expect(try ComparisonFolder.localEntry(original).matchesExactly(approved))
  #expect(throws: Failure.self) { try UploadSnapshot(original, reviewed: approved) }
  try fm.removeItem(at: folder)
  try fm.createDirectory(at: folder, withIntermediateDirectories: false)
  try content.write(to: original)
  #expect(throws: Failure.self) { try UploadSnapshot(original, reviewed: approved) }
}

private struct UploadCase: Sendable {
  let folder: URL
  let account: Account
  let destination: Storage
  let root: String

  init(
    _ staging: URL, account original: Account, prefix: String,
    scoped: String = "review-upload"
  ) throws {
    var account = original
    account.profile.root = scoped
    self.account = account
    destination = try Storage(account)
    root = prefix
    folder = staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
  }

  @discardableResult
  func write(_ name: String, _ bytes: Data? = nil) throws -> URL {
    let path = folder.appendingPathComponent(name, isDirectory: bytes == nil)
    try FileManager.default.createDirectory(
      at: bytes == nil ? path : path.deletingLastPathComponent(), withIntermediateDirectories: true)
    if let bytes { try bytes.write(to: path, options: .withoutOverwriting) }
    return path
  }

  func preview() async throws -> TransferPreview {
    try await TransferPreview.load(from: .local(folder), to: .remote(destination, root))
  }
  func review() async throws -> ReviewedS3Additions {
    try await preview().selectS3Additions().prepare()
  }
}

func verifyS3Additions(_ account: Account) async throws {
  let fm = FileManager.default
  let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
  try fm.createDirectory(at: base, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: base) }
  let records = base.appendingPathComponent("Batches", isDirectory: true)
  let trial = try UploadCase(base, account: account, prefix: "Inbox")
  let storage = trial.destination
  let large = Data(repeating: 70, count: (16 << 20) + 5)
  let local = Data("local".utf8)
  try trial.write("keep", local)
  try trial.write("Case", local)
  try trial.write("New/nested/cafe\u{301}.txt", local)
  try trial.write("New/nested/two", Data())
  try trial.write("New/tmp/.draft", local)
  try trial.write("New/empty")
  try trial.write("New/unselected", local)
  try trial.write("Existing/large", large)
  try trial.write(".hidden", local)
  let link = trial.folder.appendingPathComponent("link")
  try fm.createSymbolicLink(at: link, withDestinationURL: base)
  let preview = try await trial.preview()
  try #require(preview.offersS3Upload && !preview.offersDownload)
  let created = try await preview.matching(action: .create, query: "")
  #expect(!created.contains { ["Case", "keep", "link"].contains(preview.items[$0].id) })
  let filtered = created.filter { preview.items[$0].id != "New/unselected" }
  let hidden = try await preview.matching(action: .create, query: ".draft")
  let empty = try await preview.selectS3Additions(hidden)
  #expect(empty.dotFiles == 1 && empty.items.isEmpty)
  await #expect(throws: Failure.self) { try await empty.prepare() }
  await #expect(throws: Failure.self) { try await preview.selectS3Additions([]) }
  let included = try await preview.selectS3Additions(hidden, includingDotFiles: true)
  #expect(included.files == 1 && included.folders == 2 && included.markers == 0)
  #expect(included.items.last?.key == "Inbox/New/tmp/.draft")
  let selected = try await preview.selectS3Additions(filtered)
  let source = try await LocalCopyFolder.inspect(selected.local)
  try selected.checkSource(source)
  let otherFolder = try await LocalCopyFolder.inspect(base)
  #expect(throws: Failure.self) { try selected.checkSource(otherFolder) }
  #expect(selected.dotFiles == 2 && selected.files == 3 && selected.folders == 4)
  #expect(selected.empty == ["Inbox/New/empty", "Inbox/New/tmp"])
  #expect(selected.bytes == Int64(large.count + local.count))
  let localProgress = Mutex([S3ReviewProgress]())
  let reviewed = try await selected.prepare { sample in localProgress.withLock { $0.append(sample) }
  }
  let scan = localProgress.withLock { $0 }
  #expect(scan.last == .checkingBatch)
  let scanned = scan.compactMap { sample -> Int? in
    guard case .file(let item, .preparing(let step)) = sample, step.phase == .checkingSource,
      step.bytes == 0, step.total != nil
    else { return nil }
    return item.number
  }
  #expect(scanned == [1, 2, 3])
  #expect(storage.transportHealth.operations["PUT", default: 0] == 0)
  #expect(storage.transportHealth.operations["GET", default: 0] == 0)
  let remoteProgress = Mutex([S3ReviewProgress]())
  try await reviewed.send(
    control: DownloadControl(), recordingAt: records,
    observe: { sample in
      remoteProgress.withLock { $0.append(sample) }
    })
  #expect(try Journal.pending(storage.profile.id, base: records).isEmpty)
  let published = remoteProgress.withLock { $0 }
  #expect(published.last == .checkingBatch)
  var prior: Int64 = 0
  var n = 0
  var snapshots = 0
  var hashes = 0
  var uploads = 0
  var reads = 0
  for sample in published.dropLast() {
    switch sample {
    case .folder(let item):
      n += 1
      #expect(item.number == n && item.prior == prior)
    case .file(let item, let counter):
      #expect(item.number == n + 1 && item.count == 5 && item.prior == prior)
      switch counter {
      case .preparing(let step):
        if step.phase == .copyingSnapshot && step.bytes == 0 { snapshots += 1 }
        if step.phase == .checkingSnapshot && step.bytes == 0 { hashes += 1 }
      case .sending(let sent, let size):
        #expect(uploads == reads)
        if sent == size { uploads += 1 }
      case .reading(let done, let size):
        #expect(uploads == reads + 1)
        if done == size {
          reads += 1
          prior += done
          n += 1
        }
      }
    case .checkingPrefix, .checkingBatch: Issue.record("Early batch confirmation")
    }
  }
  #expect(snapshots == 3 && hashes == 3 && uploads == 3 && reads == 3)
  #expect(prior == selected.bytes && n == 5)
  #expect(try Data(contentsOf: trial.folder.appendingPathComponent("keep")) == local)
  let writes = storage.transportHealth.operations["PUT", default: 0]
  await #expect(throws: Failure.self) {
    try await reviewed.send(control: DownloadControl(), recordingAt: records)
  }
  #expect(storage.transportHealth.operations["PUT", default: 0] == writes)
  let again = try await trial.preview()
  let remaining = try await again.selectS3Additions()
  #expect(remaining.items.map(\.key) == ["Inbox/New/unselected"])

  // Root listing and an existing decomposed prefix require different handling.
  let missing = try UploadCase(base, account: account, prefix: "", scoped: "review-upload/Absent")
  try missing.write("ghost", local)
  await #expect(throws: Failure.self) { try await missing.review() }
  let rootless = try UploadCase(
    base, account: account, prefix: "", scoped: "review-upload/Anchored")
  try rootless.write("ghost", local)
  let rooted = try await rootless.review()
  let peer = rootless.account
  await #expect(throws: Failure.self) {
    try await rooted.send(control: DownloadControl(), recordingAt: records) { _, _ in
      do { try Remote(peer).call(peer.profile.url("prior"), method: "DELETE") } catch {
        Issue.record(error)
      }
    }
  }
  let top = try UploadCase(base, account: account, prefix: "")
  try top.write("root-new", local)
  try await top.review().send(control: DownloadControl(), recordingAt: records)
  let decomposed = try UploadCase(base, account: account, prefix: "Café")
  try decomposed.write("visita", local)
  let checked = try await decomposed.review()
  #expect(checked.selection.prefix.utf8.elementsEqual("Cafe\u{301}".utf8))
  try await checked.send(control: DownloadControl(), recordingAt: records)

  #if DEBUG
    try await exerciseUploadRaces(base, account: account)
  #endif
  print(
    "PASS reviewed S3 additions, filtered paths, NFC, existing prefix, empty markers and multipart")
}

#if DEBUG
  private func checkBatchRecord(
    _ event: String, records: URL, first: String, two: Bool, account: Account
  ) async throws {
    var reader = account
    reader.profile.readOnly = true
    let profile = reader.profile
    let store = try Storage(reader)
    let ready = try await S3BatchRecord.history(profile.id, base: records).records
    if event == "expired" || event == "cancel" {
      #expect(ready.isEmpty)
      return
    }
    try #require(ready.count == 1)
    let folder = ready[0].id
    let receipt = try await S3BatchRecord.load(folder, profile: profile, base: records)
    try #require(receipt.count == (two ? 2 : 1))
    #expect(
      receipt.confirmed
        == (["after", "pause", "stop", "between", "alias", "parent-alias"].contains(event) ? 1 : 0),
      "Event \(event)")
    #expect(store.transportHealth.operations.isEmpty)
    let token = store.sessionGeneration
    if ["case", "marker", "alias", "parent-alias", "ancestor-before", "ancestor-after"].contains(
      event)
    {
      await #expect(throws: Failure.self) { try await receipt.check(using: store, session: token) }
    } else {
      let result = try await receipt.check(using: store, session: token)
      let expected: S3BatchReport.Outcome =
        switch event {
        case "stop", "between": .confirmed
        case "lost", "empty-lost": .unconfirmed
        case "pause", "after", "peer", "different", "rewritten": .different
        default: .missing
        }
      let relative = receipt.prefix.appendingRemote(first) + (event == "empty-lost" ? "/" : "")
      #expect(result.paths(expected, 0..<2).contains(relative), "Event \(event)")
      if two { #expect(result.paths(.missing, 0..<2).contains("z-" + event), "Event \(event)") }
      let count = S3BatchReport.Outcome.allCases.reduce(0) { $0 + result.count($1) }
      #expect(count == receipt.count && result.received <= receipt.bytes)
      if event == "lost" {
        #expect(result.received == 5)
        #expect(store.transportHealth.operations["GET"] == 1)
      }
    }
    #expect(
      store.transportHealth.operations.keys.allSatisfy { ["GET", "LIST", "HEAD"].contains($0) })
    let requests = store.transportHealth.requests
    store.resetSession()
    await #expect(throws: Failure.self) { try await receipt.check(using: store, session: token) }
    #expect(store.transportHealth.requests == requests)
    #expect(try await S3BatchRecord.history(profile.id, base: records).total == 1)
  }

  private func exerciseUploadRaces(_ base: URL, account: Account) async throws {
    let fm = FileManager.default
    let original = Data("local".utf8)
    let other = Data("other".utf8)
    let alternative = base.appendingPathComponent("other")
    try other.write(to: alternative)
    let empty = base.appendingPathComponent("empty")
    try Data().write(to: empty)
    var events = [
      "cancel", "expired", "changed", "link", "peer", "lost", "marker", "after",
      "branch", "case", "removed", "pause", "stop", "between", "different", "empty-lost",
      "rewritten", "erased", "missing",
    ]
    if ProcessInfo.processInfo.environment["MOUNTLY_DISTINCT_KEYS"] == "1" {
      events += ["ancestor-before", "ancestor-after", "alias", "parent-alias"]
    }
    for event in events {
      let records = base.appendingPathComponent("Batches-" + event, isDirectory: true)
      let folder =
        switch event {
        case "removed": "Guard"
        case "ancestor-before": "Already/Seen"
        case "ancestor-after": "Existing/Child"
        default: ""
        }
      let trial = try UploadCase(base, account: account, prefix: folder)
      let first =
        event == "branch" ? "branch/child" : event == "parent-alias" ? "album/child" : event
      let isMarker = event == "marker" || event == "empty-lost"
      let file = try trial.write(first, isMarker ? nil : original)
      let two = ["pause", "stop", "between", "rewritten", "erased", "missing", "ancestor-after"]
        .contains(event)
      if two { try trial.write("z-" + event, original) }
      let control = DownloadControl()
      let review = try await trial.review()
      let timestamp = try #require(
        try fm.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
      let peer = trial.account
      let store = trial.destination
      if event == "cancel" { control.cancel() }
      if event == "expired" { store.resetSession() }
      if ["peer", "lost", "marker", "different", "empty-lost"].contains(event) {
        try await store.interceptPublication { key in
          guard key == first else { throw Failure("Unexpected path") }
          let published = event == "lost" ? file : event == "empty-lost" ? empty : alternative
          try Remote(peer).call(
            peer.profile.url(key, directory: isMarker),
            headers: ["If-None-Match: *"], upload: published)
          if ["lost", "empty-lost", "different"].contains(event) {
            throw Failure("Lost reply", 502)
          }
        }
      }
      if ["rewritten", "erased", "missing", "ancestor-after"].contains(event) {
        try await store.observeWriteStages { stage in
          guard stage == (event == "missing" ? "verifying" : "checkedBytes") else { return }
          do {
            let other = Remote(peer)
            switch event {
            case "rewritten": try other.call(peer.profile.url(first), upload: alternative)
            case "ancestor-after":
              try other.call(
                peer.profile.url("EXISTING/peer"), headers: ["If-None-Match: *"],
                upload: alternative)
            default: try other.call(peer.profile.url(first), method: "DELETE")
            }
          } catch { Issue.record(error) }
        }
      }
      if event == "alias" || event == "parent-alias" {
        control.observeFolderVerification { _ in
          do {
            let otherKey = event == "alias" ? "ALIAS" : "Album/peer"
            try Remote(peer).call(
              peer.profile.url(otherKey), headers: ["If-None-Match: *"], upload: alternative)
          } catch { Issue.record(error) }
        }
      }
      if event == "after" {
        control.observeFolderVerification { _ in
          do { try Remote(peer).call(peer.profile.url(first), upload: alternative) } catch {
            Issue.record(error)
          }
        }
      }
      do {
        try await review.send(control: control, recordingAt: records) { done, _ in
          let fm = FileManager.default
          do {
            if done == 0 {
              switch event {
              case "changed":
                try other.write(to: file)
                try fm.setAttributes([.modificationDate: timestamp], ofItemAtPath: file.path)
              case "link":
                try fm.removeItem(at: file)
                try fm.createSymbolicLink(at: file, withDestinationURL: alternative)
              case "branch", "case":
                try Remote(peer).call(
                  peer.profile.url(event == "branch" ? "branch/peer" : "CASE"),
                  headers: ["If-None-Match: *"], upload: alternative)
              case "ancestor-before":
                try Remote(peer).call(
                  peer.profile.url("ALREADY/peer"), headers: ["If-None-Match: *"],
                  upload: alternative)
              case "removed":
                try Remote(peer).call(peer.profile.url("Guard/prior"), method: "DELETE")
              default: break
              }
            } else if done == original.count && two {
              if event == "stop" { control.cancel() }
              if event == "pause" {
                control.pause()
                try Remote(peer).call(peer.profile.url(first), upload: alternative)
                control.resume()
              }
              if event == "between" {
                try other.write(to: trial.folder.appendingPathComponent("z-" + event))
              }
            }
          } catch {
            control.cancel()
            Issue.record(error)
          }
        }
        Issue.record("Accepted a race during S3 upload \(event)")
      } catch is CancellationError {
        #expect(event == "stop" || event == "cancel")
      } catch let issue as Failure {
        #expect(event != "stop" && event != "cancel")
        let notice = L(
          "O conteúdo conferido está no S3, mas a autoria do envio é incerta. O lote foi interrompido."
        )
        #expect(issue.message.hasPrefix(notice) == (event == "lost" || event == "empty-lost"))
        if event == "different" { #expect(issue.message == "Lost reply") }
        if event == "lost" || event == "different" {
          #expect(store.transportHealth.operations["GET"] == 1)
        }
      }
      try await checkBatchRecord(
        event, records: records, first: first, two: two, account: peer)
      let attempts = store.transportHealth.operations["PUT", default: 0]
      if event == "ancestor-before" { #expect(attempts == 0) }
      if ["rewritten", "erased", "missing", "ancestor-after"].contains(event) {
        #expect(attempts == 1)
      }
      await #expect(throws: Failure.self) {
        try await review.send(control: DownloadControl(), recordingAt: records)
      }
      #expect(store.transportHealth.operations["PUT", default: 0] == attempts)
      if !isMarker {
        #expect(
          try Data(contentsOf: file) == (["changed", "link"].contains(event) ? other : original))
      }
    }
    print("PASS reviewed S3 races, no automatic replay or rollback")
  }
#endif
