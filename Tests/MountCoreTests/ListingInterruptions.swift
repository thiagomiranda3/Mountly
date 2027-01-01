import Foundation
import Synchronization
import Testing

@testable import MountCore

final class CatalogProbe: Sendable {
  private let report: @Sendable (String) -> Void
  init(report: @escaping @Sendable (String) -> Void = { print($0) }) {
    self.report = report
  }
  let ranges = Mutex<[Range<Int64>]>([])
  func capture(_ storage: Storage) {
    #if DEBUG || MOUNTLY_BENCH
      storage.readActivity.observeRequests { [weak self] range in
        self?.ranges.withLock { if $0.count < 8192 { $0.append(range) } }
      }
    #endif
  }
  private func inspect(_ names: [String], _ expected: Set<String>, api: String) -> Bool {
    var missing = expected
    var extras = [String]()
    for name in names {
      if missing.remove(name) == nil { extras.append(name) }
    }
    guard names.count == expected.count && extras.isEmpty && missing.isEmpty else {
      let gaps = missing.sorted()
      report(
        "MISMATCH api=\(api) actual=\(names.count) expected=\(expected.count) extras=\(extras.count) first=\(extras.prefix(5)) missing=\(gaps.count) first=\(gaps.prefix(5)) last=\(gaps.suffix(5))"
      )
      return false
    }
    return true
  }
  /// Check exact membership in the common on-disk order without retaining
  /// a second copy of a large catalog. FileManager does not promise order.
  private func matches(_ names: [String], items: [Entry]) -> Bool {
    guard names.count == items.count else { return false }
    if names.elementsEqual(items, by: { $0.utf8.elementsEqual($1.name.utf8) }) { return true }
    var remaining = Set(items.map(\.name))
    guard remaining.count == items.count else { return false }
    for name in names {
      guard let original = remaining.remove(name), original.utf8.elementsEqual(name.utf8)
      else { return false }
    }
    return remaining.isEmpty
  }

  @discardableResult
  func check(_ directory: URL, items: [Entry], trial: Int) throws -> ContinuousClock.Instant {
    let fm = FileManager.default
    let failure: Error
    do {
      let names = try fm.contentsOfDirectory(atPath: directory.path)
      let enumerated = ContinuousClock.now
      if matches(names, items: items) { return enumerated }
      _ = inspect(names, Set(items.map(\.name)), api: "Foundation")
      failure = Failure("Incorrect directory membership at trial \(trial)")
    } catch {
      let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
      report("MISMATCH api=Foundation error=\(error) cause=\(String(describing: underlying))")
      failure = error
    }
    // Diagnose the first failure without accepting a later successful read.
    diagnose(directory, expected: Set(items.map(\.name)), trial: trial)
    throw failure
  }

  private func diagnose(_ directory: URL, expected: Set<String>, trial: Int) {
    #if DEBUG || MOUNTLY_BENCH
      let initial = ranges.withLock { $0 }
    #endif
    var raw = [String]()
    if let stream = opendir(directory.path) {
      defer { closedir(stream) }
      while true {
        errno = 0
        guard let entry = readdir(stream) else {
          report("END readdir errno=\(errno)")
          break
        }
        let name = withUnsafeBytes(of: &entry.pointee.d_name) {
          String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
        }
        if name != "." && name != ".." { raw.append(name) }
      }
      report("FOLLOWUP readdir valid=\(inspect(raw,expected,api:"readdir"))")
    } else {
      report("FOLLOWUP opendir errno=\(errno)")
    }
    let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    if fd >= 0 {
      defer { close(fd) }
      var bulk = [String]()
      do {
        let supported = try DirectoryBatch.edit.read(fd) { bulk.append($0.name) }
        let valid = supported && inspect(bulk, expected, api: "getattrlistbulk")
        report("FOLLOWUP getattrlistbulk supported=\(supported) valid=\(valid)")
      } catch {
        report("FOLLOWUP getattrlistbulk rows=\(bulk.count) error=\(error)")
      }
    } else {
      report("FOLLOWUP open errno=\(errno)")
    }
    do {
      let second = try FileManager.default.contentsOfDirectory(atPath: directory.path)
      report("FOLLOWUP Foundation valid=\(inspect(second,expected,api:"second"))")
    } catch {
      report("FOLLOWUP Foundation error=\(error)")
    }
    #if DEBUG || MOUNTLY_BENCH
      report(
        "PROBE trial=\(trial) rangeCount=\(initial.count) unique=\(Set(initial).count) tail=\(initial.suffix(6)) followup=\(ranges.withLock {$0.count}-initial.count)"
      )
    #else
      report("PROBE trial=\(trial) range trace disabled in release")
    #endif
  }
}

@Test func catalogProbeChecksAllNamesAndKeepsTheFirstFailure() throws {
  let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
  let fm = FileManager.default
  try fm.createDirectory(at: directory, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: directory) }
  let reports = Mutex([String]())
  let probe = CatalogProbe { output in
    reports.withLock { $0.append(output) }
    // Simulate an apparently healthy second enumeration after a bad first one.
    if output.hasPrefix("MISMATCH api=Foundation actual=") {
      try? FileManager.default.moveItem(
        at: directory.appending(path: "c"), to: directory.appending(path: "b"))
    }
  }
  let items = ["a", "b", "last"].map { Entry(name: $0) }
  for item in items {
    try Data().write(to: directory.appending(path: item.name), options: .withoutOverwriting)
  }
  try probe.check(directory, items: items, trial: 1)
  try probe.check(directory, items: Array(items.reversed()), trial: 2)
  try fm.moveItem(at: directory.appending(path: "b"), to: directory.appending(path: "c"))
  #expect(throws: Failure.self) { try probe.check(directory, items: items, trial: 3) }
  #expect(reports.withLock { $0.contains("FOLLOWUP Foundation valid=true") })
  let missing = directory.appending(path: "absent")
  #expect(throws: CocoaError.self) { try probe.check(missing, items: items, trial: 4) }
}

private struct ListingPlan: Decodable {
  let kind: String
  let port: Int
  let faults: [String]
}

private func invalidateDuringListing(
  _ mode: String, storage: Storage, marker: URL, last: String
) async throws {
  let release = marker.appendingPathExtension("release")
  let target = marker.appendingPathExtension("local")
  let transfer = DownloadControl()
  let generation = storage.currentSession
  let cancelRead = mode == "late-copy" || mode == "late-folder" || mode == "late-review"
  if mode == "late-reuse" {
    _ = try await storage.list("")
    storage.refresh()
  }
  let ended = Mutex(false)
  let job = Task {
    defer { ended.withLock { $0 = true } }
    switch mode {
    case "late-list", "late-reuse": _ = try await storage.list("")
    case "late-stat": _ = try await storage.stat(last)
    case "late-missing": _ = try await storage.stat("missing.txt")
    case "late-image": _ = try await storage.imageEntries("", remaining: 200_000)
    case "late-snapshot": _ = try await storage.snapshot("")
    case "late-resolve": _ = try await storage.resolvedFile(last)
    case "late-review":
      _ = try await storage.offlineReader(session: generation.generation).list("")
    case "late-folder":
      try await storage.downloadFolder("", to: target, control: transfer, selection: [last: false])
      { _, _ in }
    case "late-copy":
      try await storage.download(last, to: target, control: transfer, verifiedCopy: true) { _, _ in
      }
    case "late-browse": _ = try await storage.browse("")
    case "late-finder": _ = try await storage.finderList("")
    default: throw Failure("Unknown test operation")
    }
  }
  let fm = FileManager.default
  for _ in 0..<1000 where !fm.fileExists(atPath: marker.path) {
    try await Task.sleep(for: .milliseconds(10))
  }
  guard fm.fileExists(atPath: marker.path) else {
    job.cancel()
    try Data().write(to: release)
    _ = try? await job.value
    throw Failure("Directory request never reached the server")
  }
  #if DEBUG
    #expect(storage.readWaiters.count == 1)
  #endif
  let start = ContinuousClock.now
  if mode == "late-review" {
    job.cancel()
  } else if cancelRead {
    transfer.cancel()
  } else {
    storage.resetSession()
  }
  // The server withholds the answer until we release it. Rejecting the
  // response later still leaves the next folder blocked on the same queue.
  while !ended.withLock({ $0 }) && start.duration(to: .now) < .seconds(2) {
    try await Task.sleep(for: .milliseconds(2))
  }
  let interrupted = ended.withLock { $0 }
  let elapsed = start.duration(to: .now)
  try Data().write(to: release, options: .withoutOverwriting)
  #expect(interrupted, "Still waiting for \(storage.profile.kind.rawValue) \(mode)")
  print("INTERRUPTED \(storage.profile.kind.rawValue) \(mode) \(interrupted) \(elapsed)")
  do {
    try await job.value
    Issue.record("Accepted stale \(mode) from \(storage.profile.kind)")
  } catch is CancellationError where cancelRead {
    #expect(storage.currentSession == generation)
    #expect(!fm.fileExists(atPath: target.path))
    #expect(!fm.fileExists(atPath: CopyCheckpoint.folder(for: target).path))
    #expect(!fm.fileExists(atPath: FolderCopy.staging(target).path))
    print("REFUSED \(storage.profile.kind.rawValue) \(mode) cancelled")
  } catch let failure as Failure {
    #expect(!cancelRead && failure.status == 502)
    print("REFUSED \(storage.profile.kind.rawValue) \(mode) status=\(failure.status)")
  }
  let state = await storage.statistics()
  #expect(state.entries == 0 && !state.connected)
  #if DEBUG
    #expect(storage.readWaiters.count == 0)
  #endif
}

/// A duplicate anywhere in the listing makes a different key's absence
/// untrustworthy. Use only the loopback server supplied by listing_failures.py.
private func checkDuplicateAction(_ mode: String, profile: Profile, root: URL) async throws {
  var p = profile
  p.readOnly = false
  p.localDisk = false
  if p.kind.usesFTP { p.exclusiveFTPWriter = true }
  let target = try Storage(Account(p, secret: "test-only"))
  #if DEBUG
    let page = LabDirectoryPage()
    try await page.attach(target)
  #endif
  let absent = "slot-03.bin"
  let source = "slot-14.bin"
  let incoming = Data("local".utf8)
  let journal = try Journal(profile: p, path: absent, size: 5, version: "", base: root)
  try incoming.write(to: journal.file)
  let hash = try fileDigest(journal.file)
  try journal.beginUpload(hash)
  do {
    switch mode {
    case "duplicate-put":
      try await target.apply(.put(journal.file, nil), to: absent, expected: hash, journal: journal)
    case "duplicate-delete": try await target.apply(.delete, to: source, ifMatch: "\"v1\"")
    case "duplicate-move":
      try await target.apply(.move(absent), to: source, moveRoot: root.appending(path: "move-logs"))
    case "duplicate-copy":
      let entry = Entry(name: source, size: 5, etag: "\"v1\"")
      try await target.apply(.copyS3(absent, entry), to: source)
    default: throw Failure("Unexpected duplicate scenario")
    }
    Issue.record("Ambiguous S3 page allowed \(mode)")
  } catch let failure as Failure {
    #expect(failure.status == 409)
    let lines = failure.localizedDescription.components(separatedBy: "\n")
    #expect(lines.count == 3 && lines[1] == "/slot-08.bin")
    #if DEBUG
      #expect(
        page.counts == "pages=1 keys=4 distinct=3 repeatedPages=1 parsed=4 unique=3 identical=true")
    #endif
    let info = await target.statistics()
    #expect(info.requests == 1 && info.entries == 0 && info.bytes == 0)
    #expect(try Data(contentsOf: journal.file) == incoming)
    #expect(try PendingUpload(folder: journal.folder).state == "uploading")
    print("REFUSED S3 \(mode) before changing anything")
  }
}

// Hold the first content response open until the actual transport has
// stopped. An early UI result alone must not satisfy this test.
private func cancelSilentStream(_ profile: Profile, in base: URL) async throws {
  let account = Account(profile, secret: "test-only")
  let store = try Storage(account)
  let kind = profile.kind.rawValue
  let marker = base.appending(path: "request-\(kind).silent")
  let resume = base.appending(path: "request-\(kind).resume")
  let entry = Entry(name: "silent.bin", size: 65536, etag: profile.kind.web ? "\"v1\"" : "")
  let stream = BulkReader()
  let range = 0..<entry.size
  let ticket = try #require(
    stream.start(account: account, path: entry.name, entry: entry, range: range))
  let control = DownloadControl()
  let task = Task {
    try await store.consume(
      entry.name, entry: entry, range: range, prepared: ticket, copyControl: control
    ) { _ in Issue.record("Silent reader delivered data") }
  }
  defer {
    try? Data().write(to: resume, options: .withoutOverwriting)
    stream.stop()
    task.cancel()
  }
  let limit = ContinuousClock.now + .seconds(8)
  while !FileManager.default.fileExists(atPath: marker.path) {
    try #require(!stream.available && ContinuousClock.now < limit)
    try await Task.sleep(for: .milliseconds(5))
  }
  let start = ContinuousClock.now
  control.cancel()
  while !stream.available {
    try #require(ContinuousClock.now - start < .seconds(4))
    try await Task.sleep(for: .milliseconds(5))
  }
  await #expect(throws: CancellationError.self) { try await task.value }
  #expect(stream.totals.0 == 1 && stream.totals.1 == 0)
  print("SILENT_BULK", kind, start.duration(to: .now))

  // Reuse the same slot before allowing the first server request to end.
  let next = Entry(name: "recovered.bin", size: entry.size, etag: entry.etag)
  let live = try #require(
    stream.start(account: account, path: next.name, entry: next, range: range))
  var received = Data()
  try await store.consume(
    next.name, entry: next, range: range, prepared: live, copyControl: DownloadControl()
  ) { received.append($0) }
  #expect(received == Data((0..<Int(entry.size)).map { UInt8($0 % 251) }))
  #expect(stream.totals.0 == 2 && stream.totals.1 == entry.size)
  print("FRESH_BULK", kind, received.count)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_LIST_LAB"] != nil))
func interruptedCatalogRoundTrip() async throws {
  let env = ProcessInfo.processInfo.environment
  let input = try #require(env["MOUNTLY_LIST_LAB"])
  let plans = try JSONDecoder().decode([ListingPlan].self, from: Data(input.utf8))
  let count = try #require(env["MOUNTLY_LIST_COUNT"].flatMap(Int.init))
  let mount = env["MOUNTLY_LIST_MOUNT"] == "1"
  let repeatMounts = try #require(env["MOUNTLY_LIST_REPEAT"].flatMap(Int.init))
  try #require((1...50).contains(repeatMounts))
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  for plan in plans {
    var p = Profile()
    p.name = "Check-" + String(p.id.uuidString.prefix(6))
    p.kind = try #require(Provider(rawValue: plan.kind))
    p.host = "127.0.0.1"
    p.port = plan.port
    p.allowPlain = true
    p.user = "fixture"
    if p.kind == .sftp { p.known = try #require(env["MOUNTLY_TEST_HOSTS"]) }
    if p.kind == .s3 { p.bucket = "listing-test" }
    p.localDisk = true
    p.hideLocalDisk = true
    let packed = env["MOUNTLY_LIST_CATALOG"] == "1"
    if packed {
      p.largeCatalog = true
      p.ttl = 3600
    }
    if plan.faults.contains("late-list") {
      try await cancelSilentStream(
        p, in: URL(fileURLWithPath: try #require(env["MOUNTLY_LIST_SCRATCH"])))
    }
    let storage = try Storage(Account(p, secret: "test-only"))
    let last = String(format: "file-%06d.txt", count - 1)
    #if DEBUG
      let trace = LabDirectoryPage()
      if p.kind == .s3 { try await trace.attach(storage) }
    #endif
    for mode in plan.faults {
      if mode.hasPrefix("late-") {
        let marker = URL(fileURLWithPath: try #require(env["MOUNTLY_LIST_SCRATCH"]))
          .appending(path: "request-\(plan.kind).\(mode)")
        try await invalidateDuringListing(mode, storage: storage, marker: marker, last: last)
        continue
      }
      if p.kind == .s3
        && ["duplicate-put", "duplicate-delete", "duplicate-move", "duplicate-copy"].contains(mode)
      {
        try await checkDuplicateAction(mode, profile: p, root: root)
        continue
      }
      let requests = await storage.statistics().requests
      do {
        if packed {
          if ["cancel", "session"].contains(mode) {
            let marker = URL(fileURLWithPath: try #require(env["MOUNTLY_LIST_SCRATCH"]))
              .appending(path: "request-\(plan.kind).\(mode)")
            let job = Task { try await LargeCatalog.build(storage) }
            for _ in 0..<1000 where !fm.fileExists(atPath: marker.path) {
              try await Task.sleep(for: .milliseconds(10))
            }
            guard fm.fileExists(atPath: marker.path) else {
              job.cancel()
              _ = try? await job.value
              Issue.record("The listing did not reach the server")
              return
            }
            if mode == "cancel" { job.cancel() } else { storage.resetSession() }
            _ = try await job.value
          } else {
            _ = try await LargeCatalog.build(storage)
          }
          Issue.record("Accepted an incomplete packed catalog")
          continue
        }
        let items = try await storage.imageEntries("", remaining: 200_000)
        Issue.record(
          "Accepted \(plan.kind) \(mode) rows=\(items.count) last=\(items.last?.name ?? "-")")
      } catch {
        if mode.hasPrefix("duplicate-") {
          #expect((error as? Failure)?.status == 409)
          #if DEBUG
            let total = mode == "duplicate-page" ? min(count, 1230) : 4
            let pages = mode == "duplicate-page" ? 2 : 1
            let repeated = pages == 1 ? 1 : 0
            let expected =
              "pages=\(pages) keys=\(total) distinct=\(total - 1) repeatedPages=\(repeated)"
              + " parsed=\(total) unique=\(total - 1) identical=true"
            #expect(trace.counts == expected)
            print("REFUSED", mode, trace.counts)
          #endif
        }
        if mode == "cancel" { #expect(error is CancellationError) }
        if mode == "session" { #expect((error as? Failure)?.status == 502) }
        let info = await storage.statistics()
        #expect(info.entries == 0 && info.bytes == 0)
        if p.kind.usesFTP && !packed {
          let failure = try #require(error as? Failure)
          let attempts = mode == "torn-success" ? 1 : 2
          #expect(info.requests - requests == attempts)
          if mode == "abort-twice" {
            #expect(failure.interruption == .incompleteFTPList)
          } else {
            #expect(!failure.interrupted)
            #expect(failure.message == L("Listagem incompleta."))
          }
        }
        print("REFUSED \(plan.kind) \(mode) error=\(error.localizedDescription)")
      }
      storage.refresh()
    }
    if packed {
      try await packedDirectory(
        storage, root: root, count: count, mount: mount, trials: repeatMounts)
      print("RECOVERED \(plan.kind) faults=\(plan.faults.count) entries=\(count)")
      continue
    }
    let start = ContinuousClock.now
    let items = try await storage.list("")
    try #require(
      items.count == count && items.first?.name == "file-000000.txt" && items.last?.name == last)
    for (i, item) in items.enumerated() {
      guard item.name == String(format: "file-%06d.txt", i), item.size == 65536, !item.directory
      else {
        throw Failure("Incorrect \(plan.kind) recovered item \(i)")
      }
    }
    let enumerated = ContinuousClock.now
    let expected = Data((0..<65536).map { UInt8($0 % 251) })
    if p.kind.web {
      // The very first GET claims success for the whole object but
      // advertises just the first part of a larger representation.
      let item = try #require(items.last)
      do {
        _ = try await storage.read(last, entry: item, at: 0, count: expected.count)
        Issue.record("Accepted a partial object as complete")
      } catch let error as Failure {
        #expect(error.status == 502)
        #expect(await storage.statistics().bytes == 0)
        print("REFUSED \(plan.kind) partial-file error=\(error.localizedDescription)")
      }
    }
    if mount {
      for trial in 1...repeatMounts {
        let probe = CatalogProbe()
        probe.capture(storage)
        let bridge = try await Bridge.local(storage)
        defer { bridge.stop() }
        let before = await storage.statistics()
        let point = try await Mount.attach(bridge)
        let target = root.appending(path: "\(plan.kind)-\(trial).copy")
        do {
          let visible = try await bridge.finderPath(last)
          let origin = point.appending(path: visible)
          try probe.check(origin.deletingLastPathComponent(), items: items, trial: trial)
          let listed = await storage.statistics()
          #expect(listed.requests == before.requests && listed.bytes == before.bytes)
          try fm.copyItem(at: origin, to: target)
          let health = try #require(bridge.imageConnections?.statistics)
          #expect(health.failed == 0 && health.lastStatus == nil)
          print("IMAGE \(plan.kind) opens=\(health.accepted) requests=\(health.requests)")
        } catch { Issue.record(error) }
        try await Mount.ejectImage(point, owner: bridge)
        rmdir(point.path)
        #expect(try Data(contentsOf: target) == expected)
      }
    } else {
      let leaf = try #require(items.last)
      let actual = try await storage.read(last, entry: leaf, at: 0, count: 65536)
      #expect(actual == expected)
    }
    if plan.faults.contains("late-list") {
      try await cancelSilentBuffer(
        storage, stalled: items[0], next: items[1], expected: expected,
        in: URL(fileURLWithPath: try #require(env["MOUNTLY_LIST_SCRATCH"])))
    }
    print(
      "RECOVERED \(plan.kind) faults=\(plan.faults.count) entries=\(count) list=\(start.duration(to:enumerated)) open=\(enumerated.duration(to:.now))"
    )
  }
}

// Exercise the ordinary buffered read turn, including the shared
// network reader for S3. The first response stays blocked while a
// second file is fetched through the very same Storage.
private func cancelSilentBuffer(
  _ storage: Storage, stalled: Entry, next: Entry, expected: Data, in base: URL
) async throws {
  let kind = storage.profile.kind.rawValue
  let marker = base.appending(path: "request-\(kind).buffer")
  let release = base.appending(path: "request-\(kind).release")
  let control = DownloadControl()
  let task = Task {
    try await storage.consume(
      stalled.name, entry: stalled, range: 0..<stalled.size, copyControl: control,
      singleDAV: true
    ) { _ in Issue.record("Silent buffered read delivered data") }
  }
  defer {
    try? Data().write(to: release, options: .withoutOverwriting)
    control.cancel()
    task.cancel()
  }
  let limit = ContinuousClock.now + .seconds(8)
  while !FileManager.default.fileExists(atPath: marker.path) {
    try #require(ContinuousClock.now < limit)
    try await Task.sleep(for: .milliseconds(5))
  }
  let start = ContinuousClock.now
  control.cancel()
  await #expect(throws: CancellationError.self) { try await task.value }
  let stopped = start.duration(to: .now)
  var bytes = Data()
  try await storage.consume(
    next.name, entry: next, range: 0..<next.size, copyControl: DownloadControl(),
    singleDAV: true
  ) { bytes.append($0) }
  let elapsed = start.duration(to: .now)
  try #require(stopped < .seconds(4) && elapsed < .seconds(6))
  #expect(bytes == expected)
  print("FRESH_BUFFER", kind, bytes.count, "stop", stopped, "verified", elapsed)
}

private func packedDirectory(_ storage: Storage, root: URL, count: Int, mount: Bool, trials: Int)
  async throws
{
  let name = storage.profile.kind.rawValue
  let fm = FileManager.default
  let last = String(format: "file-%06d.txt", count - 1)
  let expected = Data((0..<65536).map { UInt8($0 % 251) })
  let env = ProcessInfo.processInfo.environment
  for trial in 1...trials {
    let base = try CatalogIdle()
    let start = ContinuousClock.now
    let bridge = try await Bridge.local(storage)
    defer { bridge.stop() }
    let built = ContinuousClock.now
    let catalog = try #require(bridge.image?.catalog)
    let size = try catalog.file.byteCount
    let stats = await storage.statistics()
    let result = try await bridge.searchIndex(last)
    let visible = try await bridge.finderPath(last)
    #expect(try await bridge.remotePath(visible) == last)
    #expect(result.entries.map(\.name) == [last])
    #expect(stats.entries == 0 && catalog.count == count)
    if count > LargeCatalog.directLimit { try #require(catalog.groups[""] != nil) }
    let item = try #require(result.entries.first)
    var usage = rusage()
    _ = getrusage(RUSAGE_SELF, &usage)
    print(
      "CAT \(name) items=\(count) build=\(start.duration(to:built)) search=\(built.duration(to:.now)) file=\(size) base=\(base.memory) peak=\(usage.ru_maxrss)"
    )
    #expect(await storage.statistics().requests == stats.requests)
    if storage.profile.kind.web && trial == 1 {
      do {
        _ = try await storage.read(last, entry: item, at: 0, count: 65536)
        Issue.record("Accepted partial data")
      } catch let error as Failure {
        #expect(error.status == 502)
        print("REFUSED \(name) partial-file error=\(error.localizedDescription)")
      }
    }
    if mount {
      let attach = ContinuousClock.now
      let point = try await Mount.attach(bridge)
      let mounted = ContinuousClock.now
      let copy = root.appending(path: "\(name)-\(trial).copy")
      do {
        let origin = point.appending(path: visible)
        let directory = origin.deletingLastPathComponent()
        var directories = [directory]
        if let groups = catalog.groups[""] {
          let parent = directory.deletingLastPathComponent()
          let found = try fm.contentsOfDirectory(atPath: parent.path)
          #expect(Set(found) == Set(groups.map { $0.entry.name }))
          directories = groups.map { parent.appending(path: $0.entry.name) }
        }
        let before = await storage.statistics()
        try verifyItems(in: directories, count: count, listing: true)
        let listed = ContinuousClock.now
        let after = await storage.statistics()
        #expect(before.requests == after.requests && before.bytes == after.bytes)
        let cold = env["MOUNTLY_LIST_COLD"] == "1"
        if cold { storage.refresh() }
        try fm.copyItem(at: origin, to: copy)
        let completed = ContinuousClock.now
        let health = try #require(bridge.imageConnections?.statistics)
        #expect(health.failed == 0 && health.lastStatus == nil)
        let memory = try CatalogIdle().memory
        let refreshed = await storage.statistics()
        if cold {
          #expect(refreshed.requests >= after.requests + 2)
          print(
            "COLD \(name) requests=\(refreshed.requests-after.requests) bytes=\(refreshed.bytes-after.bytes)"
          )
        }
        print(
          "IMAGE \(name) opens=\(health.accepted) mount=\(attach.duration(to:mounted)) list=\(mounted.duration(to:listed)) copy=\(listed.duration(to:completed)) memory=\(memory)"
        )
        if let delay = env["MOUNTLY_LIST_IDLE"].flatMap(Int.init), delay > 0 {
          try await Task.sleep(for: .seconds(2))
          let initial = await storage.statistics()
          let atRest = try CatalogIdle()
          try await Task.sleep(for: .seconds(delay))
          let end = try CatalogIdle()
          let final = await storage.statistics()
          #expect(initial.requests == final.requests && initial.bytes == final.bytes)
          print(
            "IDLE \(name) seconds=\(delay) requests=\(final.requests-initial.requests) cpu_us=\(end.cpu-atRest.cpu) memory=\(atRest.memory)...\(end.memory) wakeups=\(end.wakeups-atRest.wakeups)"
          )
        }
      } catch { Issue.record(error) }
      try await Mount.ejectImage(point, owner: bridge)
      rmdir(point.path)
      #expect(try Data(contentsOf: copy) == expected)
    } else {
      #expect(
        try await storage.readMounted(last, entry: item, at: 0, count: 65536, image: true)
          == expected)
    }
    if trial == trials && env["MOUNTLY_LIST_CHANGED"] == "1" {
      let prior = await storage.statistics()
      let marker = URL(fileURLWithPath: try #require(env["MOUNTLY_LIST_SCRATCH"]))
        .appending(path: "changed-" + name)
      try Data().write(to: marker, options: .withoutOverwriting)
      storage.refresh()
      do {
        _ = try await storage.readMounted(last, entry: item, at: 0, count: 65536, image: true)
        Issue.record("Expected stale catalog refusal")
      } catch let error as Failure {
        #expect(error.status == 412)
        let after = await storage.statistics()
        let extra = env["MOUNTLY_LIST_FALLBACK"] == "1" ? 2 : 1
        #expect(after.bytes == prior.bytes && after.requests == prior.requests + extra)
        print("PASS changed catalog during recheck \(name)")
      }
      if env["MOUNTLY_LIST_FAULTS"] == "1" {
        var kinds =
          name == "SFTP" ? ["second", "fallback", "missing"] : ["other", "torn", "duplicate"]
        if name == "WebDAV" { kinds += ["partial-code", "partial-header", "partial-trailer"] }
        for fault in kinds {
          let initial = await storage.statistics()
          try Data(fault.utf8).write(to: marker, options: .atomic)
          storage.refresh()
          do {
            _ = try await storage.readMounted(last, entry: item, at: 0, count: 65536, image: true)
            Issue.record("Accepted \(fault) metadata for \(name)")
          } catch let error as Failure {
            let after = await storage.statistics()
            #expect(after.bytes == initial.bytes && after.requests == initial.requests + 1)
            print("PASS refused \(fault) for \(name) status=\(error.status)")
          }
        }
      }
    }
  }
}
