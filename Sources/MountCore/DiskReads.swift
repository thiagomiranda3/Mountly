import Foundation

/// Coalesce adjacent requests without fetching gaps. While the transport is
/// suspended, additional readers of a pinned version can join the same range.
actor DiskReads {
  typealias Fetch = @Sendable (Storage, String, Entry, Int, Int) async throws -> Data
  private let fetch: Fetch
  init(
    fetch: @escaping Fetch = { storage, path, entry, offset, count in
      try await storage.read(
        path, entry: entry, at: Int64(offset), count: count, checkVersion: true)
    }
  ) { self.fetch = fetch }

  private struct Read {
    let id: UInt64
    let storage: Storage
    let generation: UInt64
    let path: String
    let entry: Entry
    let offset: Int, count: Int
    let continuation: CheckedContinuation<Data, Error>
    var end: Int { offset + count }
    func matches(_ other: Read) -> Bool {
      storage === other.storage && generation == other.generation && entry == other.entry
        && path.utf8.elementsEqual(other.path.utf8)
        && entry.etag.utf8.elementsEqual(other.entry.etag.utf8)
    }
  }

  private var nextID: UInt64 = 0
  private var pending = [Read]()
  private var readers = [Read]()
  private var activeRange: Range<Int>?
  private var draining = false
  private var originals: URL?
  private var sealed = true
  private var offlineOnly = false
  func useOriginals(in folder: URL, sealed: Bool, offlineOnly: Bool = false) {
    originals = folder
    self.sealed = sealed
    self.offlineOnly = offlineOnly
  }
  var waiting: Int { pending.count + readers.count }
  private func cancel(_ id: UInt64) {
    if let index = pending.firstIndex(where: { $0.id == id }) {
      pending.remove(at: index).continuation.resume(throwing: CancellationError())
    } else if let index = readers.firstIndex(where: { $0.id == id }) {
      readers.remove(at: index).continuation.resume(throwing: CancellationError())
    }
  }

  func get(_ storage: Storage, path: String, entry: Entry, offset: Int, count: Int) async throws
    -> Data
  {
    try Task.checkCancellation()
    guard waiting < 256 else { throw Failure(L("Leitura incompleta."), 503) }
    nextID &+= 1
    let id = nextID
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let request = Read(
          id: id, storage: storage, generation: storage.sessionGeneration,
          path: path, entry: entry, offset: offset, count: count, continuation: continuation)
        if entry.versioned, let activeRange, activeRange.lowerBound <= offset,
          activeRange.upperBound >= request.end, readers.first?.matches(request) == true
        {
          readers.append(request)
        } else {
          pending.append(request)
          if !draining {
            draining = true
            Task { await drain() }
          }
        }
      }
    } onCancel: {
      storage.endSequence()
      Task { await self.cancel(id) }
    }
  }

  private func drain() async {
    defer { draining = false }
    while !pending.isEmpty {
      let first = pending.removeFirst()
      let storage = first.storage
      let limit = max(first.count, storage.readBatchLimit)
      var start = first.offset
      var end = first.end
      readers.append(first)
      while let i = pending.firstIndex(where: { r in
        r.matches(first) && r.offset <= end && r.end >= start
          && max(r.end, end) - min(r.offset, start) <= limit
      }) {
        let next = pending.remove(at: i)
        start = min(start, next.offset)
        end = max(end, next.end)
        readers.append(next)
      }
      do {
        let data: Data
        if let originals,
          let local = try EditSession.original(
            in: originals, path: first.path, size: first.entry.size, offset: start,
            count: end - start, sealed: sealed)
        {
          data = local
        } else {
          guard !offlineOnly && (originals == nil || first.entry.versioned) else {
            throw Failure(L("Cópia local incompleta."))
          }
          activeRange = start..<end
          data = try await fetch(storage, first.path, first.entry, start, end - start)
        }
        guard data.count == end - start else { throw Failure(L("Leitura incompleta."), 502) }
        for r in readers {
          let base = data.startIndex + (r.offset - start)
          r.continuation.resume(
            returning: r.offset == start && r.end == end
              ? data : data.subdata(in: base..<(base + r.count)))
        }
      } catch { for r in readers { r.continuation.resume(throwing: error) } }
      activeRange = nil
      readers.removeAll(keepingCapacity: true)
    }
  }
}
