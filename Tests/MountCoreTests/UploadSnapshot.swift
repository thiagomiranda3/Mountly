import Foundation
import Synchronization
import Testing

@testable import MountCore

#if DEBUG
  /// Change the private staging file after its digest was approved. The server
  /// must still receive the approved revision, including across S3 part boundaries.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_TEST_PORTS"] != nil))
  func integrityPublishFromSnapshot() async throws {
    let env = ProcessInfo.processInfo.environment
    let ports = try #require(env["MOUNTLY_TEST_PORTS"]).split(separator: ",").compactMap { Int($0) }
    try #require(ports.count == fixtureProviders.count)
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let original = root.appendingPathComponent("initial")
    try Data("original".utf8).write(to: original)
    for (kind, port) in zip(fixtureProviders, ports) {
      var p = Profile()
      p.kind = kind
      p.name = "Verified snapshot"
      p.host = "127.0.0.1"
      p.port = port
      p.user = "fixture"
      p.allowPlain = true
      p.readOnly = false
      p.known = try #require(env["MOUNTLY_TEST_HOSTS"])
      p.root = "External-" + kind.rawValue
      if kind == .s3 {
        p.bucket = "mountly-test"
        p.root = "prefix/" + p.root
      } else {
        if p.kind.usesFTP { p.exclusiveFTPWriter = true }
        try Remote(Account(p, secret: "test-only")).mkdir("VerifiedSnapshot")
      }
      p.root = p.root.appendingRemote("VerifiedSnapshot")
      if p.kind.usesFTP { p.exclusiveFTPWriter = true }
      let account = Account(p, secret: "test-only")
      for mode in kind == .s3 ? ["replace", "in-place", "multipart"] : ["in-place"] {
        let storage = try Storage(account)
        let path = mode + ".dat"
        _ = try await storage.apply(.put(original, nil), to: path)
        let prior = try await storage.stat(path)
        let count = mode == "multipart" ? (16 << 20) + 13 : 65536
        let job = try Journal(
          profile: p, path: path, size: Int64(count), version: prior.etag, base: root)
        let approved = Data(repeating: 65, count: count)
        try approved.write(to: job.file)
        let digest = try fileDigest(job.file)
        try job.beginUpload(digest)
        let offset: UInt64 = mode == "multipart" ? (9 << 20) : 16
        let corrupt: @Sendable () throws -> Void = {
          if mode == "replace" {
            try Data(repeating: 66, count: count).write(to: job.file, options: .atomic)
          } else {
            let handle = try FileHandle(forUpdating: job.file)
            defer { try? handle.close() }
            try handle.seek(toOffset: offset)
            try handle.write(contentsOf: Data([66]))
          }
        }
        if kind == .s3 && mode != "multipart" {
          try await storage.interceptPublication { _ in try corrupt() }
        } else {
          try await storage.observeWriteStages { stage in
            if stage == (mode == "multipart" ? "firstPart" : "staging") { try? corrupt() }
          }
        }
        let samples = Mutex([UploadSample]())
        let observer = UploadReporter { sample in samples.withLock { $0.append(sample) } }
        var succeeded = false
        do {
          try await storage.apply(
            .put(job.file, prior), to: path, expected: digest, journal: job, progress: observer)
          succeeded = true
          try job.confirmed()
        } catch {
          print("Snapshot publication failed", kind, mode, error)
        }
        var sizes = [Int64]()
        var checked: Int64 = -1
        for sample in samples.withLock({ $0 }) {
          switch sample {
          case .preparing:
            #expect(sizes.isEmpty)
          case .sending(let done, let total):
            #expect(total == Int64(count) && done > (sizes.last ?? -1))
            sizes.append(done)
          case .reading(let done, let total):
            #expect(sizes.last == total && total == count && done > checked && done <= total)
            checked = done
          }
        }
        #expect(sizes.first == 0 && sizes.last == Int64(count))
        print("UPLOAD PROGRESS", kind, mode, sizes.count, sizes.last ?? -1)
        let second = try Storage(account)
        let current = try await second.stat(path)
        let actual = try await Data(second.verifyUpload(path, entry: current))
        let matches = actual == digest
        let originalIntact = try actual == fileDigest(original)
        print(
          "SNAPSHOT", kind, mode, "success", succeeded, "approved", matches, "original",
          originalIntact)
        #expect(matches && succeeded, "Unexpected bytes on \(kind) after \(mode)")
        let local = try #require(try? Data(contentsOf: job.file))
        #expect(local.count == count && local[Int(offset)] == 66)
        #expect(try PendingUpload(folder: job.folder).state == "confirmed")
      }
    }
  }
#endif

@Test func unlinkedUploadSnapshotSurvivesSourceChanges() throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let source = root.appendingPathComponent("stage")
  for bytes in [0, 1, (3 << 20) + 7] {
    let original = Data(repeating: 0x31, count: bytes)
    for clone in [true, false] {
      try original.write(to: source)
      let expected = try fileDigest(source)
      let snap = try UploadSnapshot(source, directory: root, allowClone: clone)
      #expect(snap.size == Int64(bytes))
      #expect(snap.digest == expected)
      if !clone { #expect(!snap.cloned) }
      #expect(try fm.contentsOfDirectory(atPath: root.path) == ["stage"])
      try Data("another".utf8).write(to: source)
      try fm.removeItem(at: source)
      #expect(try fm.contentsOfDirectory(atPath: root.path).isEmpty)
      var info = stat()
      #expect(fstat(snap.descriptor, &info) == 0)
      #expect(info.st_nlink == 0)
      #expect(fcntl(snap.descriptor, F_GETFD) & FD_CLOEXEC != 0)
      #expect(lseek(snap.descriptor, 0, SEEK_SET) == 0)
      let final = try fileDigest(descriptor: snap.descriptor) { _ in true }
      #expect(final == expected)
      if bytes > 1 { print("PASS private upload snapshot", snap.cloned ? "clone" : "copy", bytes) }
    }
  }
}

@Test func unlinkedUploadSnapshotRefusesInvalidInputs() async throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: root) }
  let source = root.appendingPathComponent("file")
  let link = root.appendingPathComponent("link")
  let approved = Data("verified".utf8)
  try approved.write(to: source)
  try fm.createSymbolicLink(at: link, withDestinationURL: source)
  #expect(throws: Failure.self) { try UploadSnapshot(link, directory: root) }
  #expect(throws: Failure.self) { try UploadSnapshot(root, directory: root) }
  #expect(throws: Failure.self) { try UploadSnapshot(source, directory: source) }
  let task = Task {
    withUnsafeCurrentTask { $0?.cancel() }
    return try UploadSnapshot(source, directory: root)
  }
  await #expect(throws: CancellationError.self) { try await task.value }
  #expect(try Data(contentsOf: source) == approved)
  #expect(try fm.contentsOfDirectory(atPath: root.path).count == 2)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_POWER_ROOT"] != nil))
func unlinkedUploadLimitedSpace() async throws {
  let env = ProcessInfo.processInfo.environment
  let root = URL(filePath: try #require(env["MOUNTLY_POWER_ROOT"]))
  let disk = root.appendingPathComponent("disk", isDirectory: true)
  var host = stat()
  var target = stat()
  var fs = statfs()
  try #require(lstat(root.path, &host) == 0 && lstat(disk.path, &target) == 0)
  try #require(host.st_dev != target.st_dev && target.st_mode & S_IFMT == S_IFDIR)
  try #require(statfs(disk.path, &fs) == 0 && fs.f_bsize > 0)
  let free = UInt64(fs.f_bavail) * UInt64(fs.f_bsize)
  try #require(free > 80 << 20 && free < 256 << 20)
  let fm = FileManager.default
  let test = disk.appendingPathComponent(UUID().uuidString, isDirectory: true)
  let source = root.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: test, withIntermediateDirectories: false)
  defer {
    try? fm.removeItem(at: source)
    try? fm.removeItem(at: test)
  }
  #if DEBUG
    // The transfer alone fits. There must also be room for WebDAVFS
    // and for a journal that is receiving a concurrent user edit.
    try await NativeReadStage.$directoryForTesting.withValue(test) {
      var demo = Profile()
      demo.kind = .demo
      demo.name = "Read admission"
      let storage = try Storage(Account(demo))
      let path = "Exemplos/100 GiB.bin"
      let entry = try await storage.stat(path)
      let size = Int64(free - UInt64(StagingSpace.margin)) * 3 / 4
      do {
        _ = try await NativeReadStage(
          storage, path: path, entry: entry, range: 0..<size, session: storage.sessionGeneration)
        Issue.record("Accepted a native read with insufficient room for WebDAVFS")
      } catch let failure as Failure {
        #expect(failure.status == 507)
      }
      #expect(storage.readActivity.snapshot() == nil)
      #expect(try fm.contentsOfDirectory(atPath: test.path).isEmpty)
      print("PASS native read refused before transfer, journal reserve and WebDAVFS space intact")
    }
  #endif
  let marker = Data("original".utf8)
  try marker.write(to: source, options: .withoutOverwriting)
  let snap = try UploadSnapshot(source, directory: test)
  #expect(!snap.cloned)
  #expect(try snap.digest == fileDigest(source))
  let file = try FileHandle(forUpdating: source)
  // This sparse file fits, but would consume the journal reserve.
  try file.truncate(atOffset: free - (32 << 20))
  defer { try? file.close() }
  var status = 0
  do { _ = try UploadSnapshot(source, directory: test) } catch let error as Failure {
    status = error.status
  }
  #expect(status == 507)
  #expect(try fm.contentsOfDirectory(atPath: test.path).isEmpty)
  try file.seek(toOffset: 0)
  #expect(try file.read(upToCount: marker.count) == marker)
  #expect(try file.seekToEnd() == free - (32 << 20))
  print("PASS snapshot fallback across volumes and insufficient headroom with original intact")
  // Each fits individually. Two outstanding snapshots must not spend the
  // same free space twice or consume the journal's 64 MiB headroom.
  let length = (free - (32 << 20)) / 2
  try file.truncate(atOffset: length)
  var snapshots = try await withThrowingTaskGroup(of: UploadSnapshot?.self) { group in
    for _ in 0..<2 {
      group.addTask {
        do { return try UploadSnapshot(source, directory: test) } catch let error as Failure
          where error.status == 507
        { return nil }
      }
    }
    var held = [UploadSnapshot]()
    for try await snapshot in group {
      if let snapshot { held.append(snapshot) }
    }
    return held
  }
  try #require(statfs(disk.path, &fs) == 0)
  let remaining = UInt64(fs.f_bavail) * UInt64(fs.f_bsize)
  print(
    "STAGE pressure initial", free, "per-file", length, "active", snapshots.count, "remaining",
    remaining)
  #expect(snapshots.count == 1)
  #expect(remaining >= 64 << 20)
  let digest = try #require(snapshots.first?.digest)
  snapshots.removeAll()
  for cancel in [false, true] {
    let writes = Mutex(0)
    let attempt = Task.detached {
      let name = test.appendingPathComponent(UUID().uuidString).path
      let fd = Darwin.open(name, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
      try #require(fd >= 0)
      defer { close(fd) }
      try #require(unlink(name) == 0)
      // A local capacity recheck may only precede the first write.
      try StagingSpace.copy(fd, bytes: Int64(length)) {
        writes.withLock { $0 += 1 }
        let written = marker.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        try #require(written == marker.count)
        if cancel {
          withUnsafeCurrentTask { $0?.cancel() }
          try Task.checkCancellation()
        }
        throw POSIXError(.EIO)
      }
    }
    do {
      try await attempt.value
      Issue.record("Unexpected simulated write success")
    } catch is CancellationError where cancel {
    } catch let error as POSIXError where !cancel && error.code == .EIO {
    }
    #expect(writes.withLock { $0 } == 1)
    let retry = try UploadSnapshot(source, directory: test)
    #expect(retry.digest == digest)
  }
  do {
    let path = test.appendingPathComponent(UUID().uuidString).path
    let fd = Darwin.open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
    try #require(fd >= 0)
    defer { close(fd) }
    try #require(unlink(path) == 0)
    try StagingSpace.copy(fd, bytes: Int64(free)) {
      Issue.record("Started a copy without room for the safety margin")
    }
    Issue.record("Admitted an oversized temporary copy")
  } catch let error as Failure where error.status == 507 {}
  print("PASS reserved space reusable after completion, cancellation and write failure")
  #expect(try fm.contentsOfDirectory(atPath: test.path).isEmpty)
  try file.seek(toOffset: 0)
  #expect(try file.read(upToCount: marker.count) == marker)
  // Bound the stream even before a client supplies a final chunk.
  var profile = Profile()
  profile.kind = .s3
  profile.name = "Limited space"
  profile.bucket = "mountly-test"
  // Both requests pass their initial check before either starts writing.
  func fixed() throws -> Journal {
    try Journal(profile: profile, path: "fixed", size: Int64(length), version: "", base: test)
  }
  let first = try fixed()
  let second = try fixed()
  let directory = try SelectedDirectory(test)
  let estimate = try LocalVault.estimatedStorage(for: Int64(length))
  let declined = try fixed()
  do {
    let grant = try StagingSpace.holdDirectory(directory.handle.fileDescriptor, bytes: estimate)
    try withExtendedLifetime(grant) {
      do {
        _ = try JournalWriter(declined)
        Issue.record("Allocated the vault's space to a journal")
      } catch let error as Failure where error.status == 507 {
        #expect(try Data(contentsOf: declined.file).isEmpty)
      }
    }
  }
  // A denied writer has already claimed its name. No later request
  // should adopt that file, even once the space is available again.
  #expect(throws: Failure.self) { _ = try JournalWriter(declined) }
  #expect(try Data(contentsOf: declined.file).isEmpty)
  func measure(_ stage: String) throws {
    var item = stat()
    try #require(stat(first.file.path, &item) == 0 && statfs(disk.path, &fs) == 0)
    print(
      "JOURNAL", stage, "bytes", item.st_size, "blocks", item.st_blocks, "available",
      UInt64(fs.f_bavail) * UInt64(fs.f_bsize))
    if stage == "closed" {
      #expect(item.st_blocks * 512 <= 64 << 10)
    }
  }
  let active = try JournalWriter(first)
  try active.write(contentsOf: marker)
  try measure("open")
  do {
    _ = try StagingSpace.holdDirectory(directory.handle.fileDescriptor, bytes: estimate)
    Issue.record("Allocated a journal's space to a vault")
  } catch let error as Failure where error.status == 507 {
    print("PASS vault and receiver honored each other's outstanding reservations")
  }
  do {
    _ = try JournalWriter(second)
    Issue.record("Admitted two receivers for the same blocks")
  } catch let error as Failure where error.status == 507 {
    #expect(try Data(contentsOf: second.file).isEmpty)
  }
  do {
    _ = try UploadSnapshot(source, directory: test)
    Issue.record("Admitted a snapshot for the receiver's blocks")
  } catch let error as Failure where error.status == 507 {
  }
  active.close()
  try measure("closed")
  #expect(try Data(contentsOf: first.file) == marker)
  // Many short failed requests used to strand a full reservation each.
  // No waiting or remount between them. Each new writer needs the same blocks.
  for index in 0..<12 {
    let interrupted = try fixed()
    let retry = try JournalWriter(interrupted)
    let bytes = Data(repeating: UInt8(index), count: index * 1024)
    try retry.write(contentsOf: bytes)
    retry.close()
    #expect(try Data(contentsOf: interrupted.file) == bytes)
  }
  print("PASS reused the same space for 12 consecutive interrupted journals")
  print("PASS concurrent fixed sizes and private copies respect outstanding writers")

  let journal = try Journal(profile: profile, path: "stream", size: nil, version: "", base: test)
  let output = try JournalWriter(journal)
  var received = 0
  var blocked = false
  do {
    for i in 0..<140 {
      try output.write(contentsOf: Data(repeating: UInt8(i), count: 1 << 20))
      received += 1
    }
  } catch let error as Failure where error.status == 507 {
    blocked = true
  }
  output.close()
  try #require(statfs(disk.path, &fs) == 0)
  let after = UInt64(fs.f_bavail) * UInt64(fs.f_bsize)
  print("STAGE stream accepted MiB", received, "remaining", after, "blocked", blocked)
  #expect(blocked && received > 0)
  #expect(after >= 64 << 20)
  let pending = try PendingUpload(folder: journal.folder)
  #expect(pending.state == "receiving")
  let backup = root.appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: backup) }
  #expect(try !pending.export(to: backup))
  let reader = try FileHandle(forReadingFrom: backup)
  defer { try? reader.close() }
  for i in 0..<received {
    let bytes = try reader.read(upToCount: 1 << 20)
    try #require(bytes == Data(repeating: UInt8(i), count: 1 << 20))
  }
  #expect(try (reader.read(upToCount: 1) ?? Data()).isEmpty)
  print("PASS exported every accepted byte of the incomplete stream")
}
