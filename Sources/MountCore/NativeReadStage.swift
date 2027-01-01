import CryptoKit
import Foundation
import Network
import Synchronization

/// WebDAVFS can report a successful EOF on an interrupted 200, even
/// with a Content-Length. Finish the remote dependency before sending
/// the status line. Only the authenticated network volume needs this.
final class NativeReadStage: Sendable {
  private enum Body: Sendable {
    case bytes(Data)
    case file(FileHandle, StagingSpace.Reservation, Data)
  }
  private let path: String
  private let entry: Entry
  private let session: UInt64
  private let range: Range<Int64>
  private let body: Body
  let revision: S3ReadRevision?
  // A large stage already has an independently verified digest. Hash
  // a small in-memory stage only for a full native response.
  var digest: Data {
    switch body {
    case .bytes(let data): return Data(SHA256.hash(data: data))
    case .file(_, _, let verified): return verified
    }
  }
  static let block = 256 << 10
  private static var incomplete: Failure { Failure(L("Leitura incompleta."), 502) }

  var versioned: Bool { entry.versioned }

  func isFor(_ path: String) -> Bool { self.path.utf8.elementsEqual(path.utf8) }

  func covers(_ path: String, entry: Entry, range: Range<Int64>, session: UInt64) -> Bool {
    self.session == session && self.range.lowerBound <= range.lowerBound
      && range.upperBound <= self.range.upperBound && isFor(path)
      && self.entry.matchesExactly(entry)
  }

  #if DEBUG
    @TaskLocal static var directoryForTesting: URL?
    @TaskLocal static var beforeVerification: (@Sendable (Int32) throws -> Void)?
  #endif

  private static func temporary() throws -> FileHandle {
    #if DEBUG
      let directory = directoryForTesting ?? URL.temporaryDirectory
    #else
      let directory = URL.temporaryDirectory
    #endif
    let name = directory.appendingPathComponent("Mountly-" + UUID().uuidString).path
    let fd = Darwin.open(name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw StagingSpace.full }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    var fs = statfs()
    guard unlink(name) == 0, fstat(fd, &info) == 0, info.st_nlink == 0,
      info.st_size == 0, info.st_mode & S_IFMT == S_IFREG, fstatfs(fd, &fs) == 0,
      fs.f_flags & UInt32(MNT_LOCAL) != 0
    else { throw StagingSpace.full }
    return handle
  }

  /// An If-Range date is not a strong validator. Read the entire
  /// current representation over one independent stream and stage only
  /// the requested suffix. Never release a byte to HTTP until both the
  /// skipped prefix and the suffix have matched the original digest.
  private static func receive(
    _ storage: Storage, path: String, entry: Entry, range: Range<Int64>, session: UInt64,
    resume: Data?, body: (Data) throws -> Void
  ) async throws -> S3ReadRevision? {
    guard let resume else {
      var revision: S3ReadRevision?
      try await storage.consume(
        path, entry: entry, range: range, browsing: true, session: session, singleDAV: true,
        completed: { revision = $0 }
      ) { try body($0) }
      return revision
    }
    guard range.lowerBound > 0, range.upperBound == entry.size else {
      throw Failure(L("Destino modificado."), 412)
    }
    let all = 0..<entry.size
    let stream = try await storage.independentStream(
      path, entry: entry, range: all, browsing: true, session: session, control: nil)
    var hash = SHA256()
    var offset: Int64 = 0
    try await storage.consume(
      path, entry: entry, range: all, prepared: stream, allowCachedFallback: false, browsing: true,
      session: session
    ) { chunk in
      try Task.checkCancellation()
      try storage.checkReadSession(session)
      guard !chunk.isEmpty, Int64(chunk.count) <= entry.size - offset else { throw incomplete }
      hash.update(data: chunk)
      let skip = max(0, range.lowerBound - offset)
      if skip < chunk.count { try body(chunk.dropFirst(Int(skip))) }
      offset += Int64(chunk.count)
    }
    guard offset == entry.size, Data(hash.finalize()) == resume else {
      throw Failure(L("Destino modificado."), 412)
    }
    return nil
  }

  init(
    _ storage: Storage, path: String, entry: Entry, range: Range<Int64>, session: UInt64,
    resume: Data? = nil, epoch: UInt64? = nil
  ) async throws {
    try Task.checkCancellation()
    try storage.checkReadSession(session)
    guard !entry.directory, range.lowerBound >= 0, range.upperBound <= entry.size,
      !range.isEmpty
    else { throw Self.incomplete }
    self.path = path
    self.entry = entry
    self.session = session
    self.range = range
    if range.count <= Self.block {
      var data = Data()
      revision = try await Self.receive(
        storage, path: path, entry: entry, range: range, session: session, resume: resume
      ) { bytes in
        guard !bytes.isEmpty, bytes.count <= range.count - data.count else { throw Self.incomplete }
        if resume == nil {
          guard data.isEmpty, bytes.count == range.count else { throw Self.incomplete }
          data = bytes
        } else {
          data.append(bytes)
        }
      }
      try Task.checkCancellation()
      try storage.checkReadSession(session)
      guard data.count == range.count else { throw Self.incomplete }
      body = .bytes(data)
      return
    }
    let file = try Self.temporary()
    let fd = file.fileDescriptor
    let length = Int64(range.count)
    let grant = try StagingSpace.reserve(
      fd, minimum: length, companion: length, keepingFree: storage.catalogReserve)
    let activity = storage.readActivity
    let epoch = epoch ?? activity.epoch
    try storage.checkReadSession(session)
    let job = activity.beginPreparation(
      storage.profile.kind == .crypt ? nil : path, length: length, epoch: epoch)
    defer { activity.endPreparation(job) }
    var next = range.lowerBound
    var hash = SHA256()
    revision = try await Self.receive(
      storage, path: path, entry: entry, range: range, session: session, resume: resume
    ) { bytes in
      try Task.checkCancellation()
      try storage.checkReadSession(session)
      guard !bytes.isEmpty, Int64(bytes.count) <= range.upperBound - next else {
        throw Self.incomplete
      }
      do { try file.write(contentsOf: bytes) } catch { throw StagingSpace.full }
      hash.update(data: bytes)
      next += Int64(bytes.count)
      activity.advancePreparation(job, to: .loading(next - range.lowerBound))
    }
    try Task.checkCancellation()
    try storage.checkReadSession(session)
    guard next == range.upperBound else { throw Self.incomplete }
    try StagingSpace.check(fd)
    activity.advancePreparation(job, to: .verifying(0))
    #if DEBUG
      try Self.beforeVerification?(fd)
    #endif
    let stored = try fileDigest(
      descriptor: fd,
      progress: { fraction in
        activity.advancePreparation(job, to: .verifying(fraction))
      },
      accepting: { info in info.st_size == length && info.st_nlink == 0 }
    )
    guard stored == Data(hash.finalize()) else { throw Self.incomplete }
    try storage.checkReadSession(session)
    body = .file(file, grant, stored)
  }

  /// The new HEAD proves the object version. Independently hash the
  /// anonymous local file again before trusting its prefix or suffix.
  func checkReplay(_ expected: Data) throws {
    guard case .file(let file, _, let original) = body,
      original == expected, range == 0..<entry.size, revision != nil
    else { throw Self.incomplete }
    try StagingSpace.check(file.fileDescriptor)
    let stored = try fileDigest(
      descriptor: file.fileDescriptor,
      accepting: { $0.st_size == self.entry.size && $0.st_nlink == 0 })
    guard stored == expected else { throw Self.incomplete }
  }

  /// Independent positions allow a native seek to share a verified download
  /// while the first request is still copying it into the macOS cache.
  func read(at offset: Int64, through end: Int64) throws -> Data {
    guard range.contains(offset), end > offset, end <= range.upperBound else {
      throw Self.incomplete
    }
    let start = Int(offset - range.lowerBound)
    let size = min(Self.block, Int(end - offset))
    switch body {
    case .bytes(let data):
      if size == data.count { return data }
      return data.dropFirst(start).prefix(size)
    case .file(let file, _, _):
      var data = Data(count: size)
      try data.withUnsafeMutableBytes { target in
        guard let address = target.baseAddress else { throw Self.incomplete }
        var done = 0
        while done < size {
          let n = pread(file.fileDescriptor, address + done, size - done, off_t(start + done))
          if n < 0 && errno == EINTR { continue }
          guard n > 0 else { throw Self.incomplete }
          done += n
        }
      }
      return data
    }
  }
}

/// Holds in-flight work and one brief read continuation. A stop cancels
/// remote preparations. After sending a 200/206, finish the immutable local
/// response even if a sleep or network change retires the source session.
final class NativeReadDelivery: Sendable {
  private typealias Work = Task<NativeReadStage, Error>
  private struct State {
    var stopped = false
    var preparing: [ObjectIdentifier: Work] = [:]
    var flights = NativeReadFlights()
    var proofs = NativeResumeProofs()
    var replay = NativeS3Replay()
  }
  private let state = Mutex(State())

  // The last reference to a stage closes an unlinked file and can
  // release reserved space. Keep that work outside the delivery lock
  // on replacements, failures and invalidations as well as expiration.
  private func updating<T: Sendable>(_ path: String?, _ change: (inout State) -> T) -> T {
    let (result, held) = state.withLock { value in
      let held = (value.flights.retaining(path), value.replay.held)
      return (change(&value), held)
    }
    withExtendedLifetime(held) {}
    return result
  }

  func attributeDate(_ path: String, session: UInt64) -> Date? {
    state.withLock { $0.proofs.attributeDate(path, session: session) }
  }

  func stop() {
    let pending = updating(nil) { value in
      value.stopped = true
      value.flights.invalidate()
      value.proofs = NativeResumeProofs()
      value.replay.invalidate()
      return Array(value.preparing.values)
    }
    for work in pending { work.cancel() }
  }

  func invalidate(_ path: String? = nil) {
    updating(path) { value in
      value.flights.invalidate(path)
      // A mutation fences all paths. Ordinary metadata probes cannot
      // serve bytes. A replay still requires a new, matching S3 HEAD.
      if path == nil { value.replay.invalidate() }
    }
  }

  func arriving() -> NativeReadFlights.Ticket? {
    state.withLock { $0.flights.arriving() }
  }

  func abandon(_ ticket: NativeReadFlights.Ticket) {
    updating(ticket.path) { $0.flights.abandon(ticket) }
  }

  func ticket(_ path: String, full: Bool, arrival: NativeReadFlights.Ticket? = nil)
    -> NativeReadFlights.Ticket?
  {
    if !full {
      if let arrival, arrival.path.utf8.elementsEqual(path.utf8) { return arrival }
      return state.withLock { $0.flights.current(path) }
    }
    return updating(path) { value in
      guard !value.stopped else { return nil }
      // Drop the extra reservation before preparing another file.
      value.replay.invalidate()
      return value.flights.begin(path)
    }
  }

  func finish(_ ticket: NativeReadFlights.Ticket, success: Bool) {
    guard let id = updating(ticket.path, { $0.flights.finish(ticket, success: success) }) else {
      return
    }
    // One delayed release only after a qualifying read, with neither the
    // file nor the bridge retained by the scheduled closure.
    let deadline = ContinuousClock.now + NativeReadFlights.lifetime
    Task.detached(priority: .utility) { [weak self] in
      try? await Task.sleep(until: deadline, clock: .continuous)
      let released = self?.state.withLock { $0.flights.expire(id) }
      // Closing an unlinked, potentially large temporary file can do I/O.
      withExtendedLifetime(released) {}
    }
  }

  func attach(_ stage: NativeReadStage, to ticket: NativeReadFlights.Ticket?) throws {
    let (stopped, deadline) = updating(ticket?.path) { value -> (Bool, ContinuousClock.Instant?) in
      guard !value.stopped, let ticket, value.flights.attach(stage, to: ticket) else {
        return (value.stopped, nil)
      }
      return (false, value.replay.offer(stage))
    }
    guard !stopped else { throw CancellationError() }
    guard let deadline else { return }
    Task.detached(priority: .utility) { [weak self] in
      var next = deadline
      while !Task.isCancelled {
        try? await Task.sleep(until: next, clock: .continuous)
        guard let later = self?.updating(nil, { $0.replay.expire() }) else { return }
        next = later
      }
    }
  }

  func share(
    _ ticket: NativeReadFlights.Ticket, entry: Entry, range: Range<Int64>, session: UInt64
  ) -> NativeReadStage? {
    updating(ticket.path) { $0.flights.share(ticket, entry: entry, range: range, session: session) }
  }

  private func prepare(
    _ io: HTTP, storage: Storage, path: String, entry: Entry,
    range: Range<Int64>, stamp: Storage.ReadStamp, resume: Data?
  ) async throws -> NativeReadStage {
    let id = ObjectIdentifier(io.conn)
    let work = try state.withLock { value -> Work in
      guard !value.stopped else { throw CancellationError() }
      let job = Task(executorPreference: Bridge.requests) {
        try await NativeReadStage(
          storage, path: path, entry: entry, range: range, session: stamp.generation,
          resume: resume, epoch: stamp.epoch)
      }
      value.preparing[id] = job
      return job
    }
    defer { state.withLock { $0.preparing[id] = nil } }
    // A future header can arrive on this socket. The monitor owns the
    // next receive, but must not retain a completed stage during idle.
    io.watchForDisconnect { [weak self] in
      let pending = self?.state.withLock { $0.preparing[id] }
      pending?.cancel()
    }
    return try await withTaskCancellationHandler {
      try await work.value
    } onCancel: {
      work.cancel()
    }
  }

  func send(
    _ io: HTTP, storage: Storage, path: String, entry: Entry, range: Range<Int64>,
    stamp: Storage.ReadStamp, status: Int, fields: [String: String],
    ticket: NativeReadFlights.Ticket?,
    receipt: inout FinderReadProofs.Reader?, datedResume: Bool = false,
    revision: S3ReadRevision? = nil
  ) async throws {
    let session = stamp.generation
    let partial = status == 206
    let expected: Data?
    if datedResume {
      guard partial, range.lowerBound > 0, range.upperBound == entry.size,
        let proof = state.withLock({ $0.proofs.expected(path, entry: entry, session: session) })
      else { throw Failure(L("Destino modificado."), 412) }
      expected = proof
    } else {
      expected = nil
    }
    let stage: NativeReadStage
    if let expected, let revision,
      let replay = state.withLock({ value in
        value.replay.match(
          path, entry: entry, revision: revision, session: session, digest: expected)
      })
    {
      try replay.checkReplay(expected)
      stage = replay
    } else if partial, !datedResume, let ticket,
      let shared = share(ticket, entry: entry, range: range, session: session)
    {
      stage = shared
    } else {
      stage = try await prepare(
        io, storage: storage, path: path, entry: entry, range: range, stamp: stamp,
        resume: expected)
    }
    try attach(stage, to: partial ? nil : ticket)
    var offset = range.lowerBound
    while offset < range.upperBound {
      let data = try stage.read(at: offset, through: range.upperBound)
      if !io.sent {
        try Task.checkCancellation()
        try storage.checkReadSession(session)
        if let expected {
          // A competing full GET can invalidate the proof during I/O.
          guard
            state.withLock({ $0.proofs.expected(path, entry: entry, session: session) }) == expected
          else { throw Failure(L("Destino modificado."), 412) }
          // Both dated paths have checked the entire object, including its prefix.
          receipt?.verifiedNativeBody(expected)
        } else if !partial, range == 0..<entry.size,
          storage.profile.kind.web || storage.profile.kind.usesRename
            || (storage.profile.kind.cloudNetworkReader && !storage.profile.usesLocalDisk)
        {
          // Bind the representation before revealing the first byte.
          // A disconnected 200 may already have populated a prefix.
          let digest = stage.digest
          if storage.profile.kind == .s3 && storage.profile.protectFinderDeletes == true {
            receipt?.verifiedNativeBody(digest)
          }
          let attributes =
            entry.name.hasPrefix("._")
            && FinderAtomicCompanion.recognizes(data, size: entry.size)
          try state.withLock { value in
            guard !value.stopped else { throw CancellationError() }
            value.proofs.observed(
              path, entry: entry, session: session, digest: digest, attributes: attributes)
          }
        }
        // A whole AppleDouble block or small document already fits in
        // memory. Keep the verified body and header in a single send,
        // without copying a large stage into the response buffer.
        if data.count == range.count && data.count <= 4096 {
          try await io.respond(status, fields, data)
        } else {
          try await io.respond(status, fields, length: range.count)
          try await io.send(data)
        }
      } else {
        try await io.send(data)
      }
      receipt?.received(data)
      storage.readActivity.received(path, at: offset, count: data.count, epoch: stamp.epoch)
      offset += Int64(data.count)
    }
  }
}
