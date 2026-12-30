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
    case file(FileHandle, StagingSpace.Reservation)
  }
  private let path: String
  private let entry: Entry
  private let session: UInt64
  private let range: Range<Int64>
  private let body: Body
  static let block = 256 << 10
  private static var incomplete: Failure { Failure(L("Leitura incompleta."), 502) }

  func covers(_ path: String, entry: Entry, range: Range<Int64>, session: UInt64) -> Bool {
    self.session == session && self.range.lowerBound <= range.lowerBound
      && range.upperBound <= self.range.upperBound && self.path.utf8.elementsEqual(path.utf8)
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

  init(_ storage: Storage, path: String, entry: Entry, range: Range<Int64>, session: UInt64)
    async throws
  {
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
      try await storage.consume(
        path, entry: entry, range: range, browsing: true, session: session, singleDAV: true
      ) { bytes in
        guard data.isEmpty, bytes.count == range.count else { throw Self.incomplete }
        data = bytes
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
    let epoch = activity.epoch
    try storage.checkReadSession(session)
    let job = activity.beginPreparation(
      storage.profile.kind == .crypt ? nil : path, length: length, epoch: epoch)
    defer { activity.endPreparation(job) }
    var next = range.lowerBound
    var hash = SHA256()
    try await storage.consume(
      path, entry: entry, range: range, browsing: true, session: session, singleDAV: true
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
      }
    ) { info in
      info.st_size == length && info.st_nlink == 0
    }
    guard stored == Data(hash.finalize()) else { throw Self.incomplete }
    try storage.checkReadSession(session)
    body = .file(file, grant)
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
    case .file(let file, _):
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

/// Holds only in-flight work. Terminating the mount cancels outstanding
/// remote preparations. After sending a 200/206, finish the immutable local
/// response even if a sleep or network change retires the source session.
final class NativeReadDelivery: Sendable {
  private typealias Work = Task<NativeReadStage, Error>
  private struct State {
    var stopped = false
    var preparing: [ObjectIdentifier: Work] = [:]
    var delivering: [ObjectIdentifier: NativeReadStage] = [:]
  }
  private let state = Mutex(State())

  func stop() {
    let pending = state.withLock { value in
      value.stopped = true
      return Array(value.preparing.values)
    }
    for work in pending { work.cancel() }
  }

  private func prepare(
    _ connection: NWConnection, storage: Storage, path: String, entry: Entry,
    range: Range<Int64>, session: UInt64
  ) async throws -> NativeReadStage {
    let id = ObjectIdentifier(connection)
    let work = try state.withLock { value -> Work in
      guard !value.stopped else { throw CancellationError() }
      let job = Task(executorPreference: Bridge.requests) {
        try await NativeReadStage(storage, path: path, entry: entry, range: range, session: session)
      }
      value.preparing[id] = job
      return job
    }
    defer { state.withLock { $0.preparing[id] = nil } }
    // The complete GET has already been consumed. This connection closes
    // after one request, so no other operation can consume this signal.
    connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, done, error in
      if done || error != nil { work.cancel() }
    }
    return try await withTaskCancellationHandler {
      try await work.value
    } onCancel: {
      work.cancel()
    }
  }

  func send(
    _ io: HTTP, storage: Storage, path: String, entry: Entry, range: Range<Int64>,
    session: UInt64, status: Int, fields: [String: String], receipt: inout FinderReadProofs.Reader?
  ) async throws {
    let epoch = storage.readActivity.epoch
    let partial = status == 206
    let sharing =
      partial
      ? state.withLock { value in
        value.delivering.values.first {
          $0.covers(path, entry: entry, range: range, session: session)
        }
      } : nil
    let stage: NativeReadStage
    if let sharing {
      stage = sharing
    } else {
      stage = try await prepare(
        io.conn, storage: storage, path: path, entry: entry, range: range, session: session)
    }
    let key = ObjectIdentifier(stage)
    try state.withLock { value in
      guard !value.stopped else { throw CancellationError() }
      if !partial { value.delivering[key] = stage }
    }
    defer {
      if !partial { state.withLock { $0.delivering[key] = nil } }
    }
    var offset = range.lowerBound
    while offset < range.upperBound {
      let data = try stage.read(at: offset, through: range.upperBound)
      if !io.sent {
        try Task.checkCancellation()
        try storage.checkReadSession(session)
        try await io.respond(status, fields, length: range.count)
      }
      try await io.send(data)
      receipt?.received(data)
      storage.readActivity.received(path, at: offset, count: data.count, epoch: epoch)
      offset += Int64(data.count)
    }
  }
}
