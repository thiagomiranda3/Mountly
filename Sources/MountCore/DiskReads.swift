import Foundation

/// Coalesce adjacent requests without fetching gaps. While the transport is
/// suspended, additional readers of a pinned version can join the same range.
actor DiskReads {
  typealias Fetch = @Sendable (Storage, String, Entry, Int, Int) async throws -> Data
  private let fetch: Fetch
  private let forImage: Bool
  init(
    forImage: Bool = false,
    fetch: Fetch? = nil
  ) {
    self.forImage = forImage
    self.fetch =
      fetch ?? { storage, path, entry, offset, count in
        try await storage.readMounted(
          path, entry: entry, at: Int64(offset), count: count, image: forImage)
      }
  }

  struct Fragment: Sendable {
    let data: Data
    let reservation: ImageTransfers.Reservation?
  }
  private struct Read {
    let id: UInt64
    let storage: Storage
    let generation: UInt64
    let path: String
    let entry: Entry
    let offset: Int, count: Int
    let continuation: CheckedContinuation<Fragment, Error>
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
  private struct Burst {
    let owner: ObjectIdentifier
    let session: UInt64
    let path: String
    let version: String
    let expires: ContinuousClock.Instant

    func continues(_ read: Read) -> Bool {
      expires > .now && owner == ObjectIdentifier(read.storage) && session == read.generation
        && path.utf8.elementsEqual(read.path.utf8)
        && version.utf8.elementsEqual(read.entry.etag.utf8)
    }
  }
  private var recentBurst: Burst?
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
    try await fragment(storage, path: path, entry: entry, offset: offset, count: count).data
  }

  func fragment(_ storage: Storage, path: String, entry: Entry, offset: Int, count: Int)
    async throws
    -> Fragment
  {
    try Task.checkCancellation()
    guard offset >= 0, count > 0, count <= 16 << 20,
      !entry.directory, Int64(offset) <= entry.size, Int64(count) <= entry.size - Int64(offset)
    else { throw Failure(L("Intervalo inválido."), 416) }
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
            let delay =
              forImage && count == 2 << 20 && entry.versioned
              && recentBurst?.continues(request) == true
              && storage.readBatchLimit >= 8 << 20 && storage.imageReadLimit == count
            // Unstructured tasks do not inherit the serving executor.
            Task(executorPreference: Bridge.requests) { await self.drain(afterDelay: delay) }
          }
        }
      }
    } onCancel: {
      storage.endSequence()
      Task(executorPreference: Bridge.requests) { await self.cancel(id) }
    }
  }

  private func drain(afterDelay delay: Bool) async {
    // DiskImages often dispatches four ranges together. Only after observing
    // a slow concurrent batch give the other requests time to arrive.
    if delay && pending.count < 4 {
      try? await Task.sleep(for: .microseconds(700), tolerance: .microseconds(100))
    }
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
        let ticket: ImageTransfers.Reservation?
        if forImage && end - start >= 256 << 10 {
          ticket = try await storage.imageTransfers.reserve(end - start)
          guard !readers.isEmpty else { continue }
          try storage.checkReadSession(first.generation)
        } else {
          ticket = nil
        }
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
          let measure =
            forImage && first.count == 2 << 20 && limit >= 8 << 20
            && first.entry.versioned && storage.imageReadLimit == first.count
          let began: ContinuousClock.Instant? = measure ? .now : nil
          data = try await fetch(storage, first.path, first.entry, start, end - start)
          if let began {
            let now = ContinuousClock.now
            if now - began >= .milliseconds(8),
              end - start > first.count
                || pending.contains(where: {
                  $0.count == first.count && $0.matches(first) && abs($0.offset - start) < limit
                })
            {
              recentBurst = Burst(
                owner: ObjectIdentifier(storage), session: first.generation, path: first.path,
                version: first.entry.etag, expires: now + .seconds(2))
            } else if now - began < .milliseconds(8) {
              recentBurst = nil
            }
          }
        }
        guard data.count == end - start else { throw Failure(L("Leitura incompleta."), 502) }
        for r in readers {
          let base = data.startIndex + (r.offset - start)
          let bytes: Data
          if r.offset == start && r.end == end {
            bytes = data
          } else if forImage && r.count >= 1 << 20 && data.count <= 8 << 20 {
            // The image transport can send a slice with a nonzero startIndex.
            // Keep small reads independent to avoid pinning a large parent.
            bytes = data[base..<(base + r.count)]
          } else {
            bytes = data.subdata(in: base..<(base + r.count))
          }
          r.continuation.resume(returning: Fragment(data: bytes, reservation: ticket))
        }
      } catch { for r in readers { r.continuation.resume(throwing: error) } }
      activeRange = nil
      readers.removeAll(keepingCapacity: true)
    }
  }
}
