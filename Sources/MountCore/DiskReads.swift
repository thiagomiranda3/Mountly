import Foundation

/// DiskImages can request several consecutive sectors concurrently and in
/// arbitrary order. While one fetch is in flight, combine adjacent queued
/// reads for the same entry. Never fetch a gap or retain an idle read window.
actor DiskReads {
  private struct Read {
    let path: String
    let entry: Entry
    let offset: Int, count: Int
    let continuation: CheckedContinuation<Data, Error>
    var end: Int { offset + count }
  }
  private var pending = [Read]()
  private var active = false
  private var originals: URL?
  func useOriginals(in folder: URL) { originals = folder }
  func get(_ storage: Storage, path: String, entry: Entry, offset: Int, count: Int) async throws
    -> Data
  {
    try Task.checkCancellation()
    guard pending.count < 256 else { throw Failure(L("Leitura incompleta."), 503) }
    return try await withCheckedThrowingContinuation { continuation in
      pending.append(
        Read(path: path, entry: entry, offset: offset, count: count, continuation: continuation))
      if !active {
        active = true
        Task { await drain(storage) }
      }
    }
  }
  private func drain(_ storage: Storage) async {
    defer { active = false }
    let limit = storage.profile.bandwidth == 0 ? 8 << 20 : 1 << 20
    while !pending.isEmpty {
      let first = pending.removeFirst()
      var start = first.offset
      var end = first.end
      var group = [first]
      while let i = pending.firstIndex(where: { r in
        r.path == first.path && r.entry == first.entry && r.offset <= end && r.end >= start
          && max(r.end, end) - min(r.offset, start) <= limit
      }) {
        let next = pending.remove(at: i)
        start = min(start, next.offset)
        end = max(end, next.end)
        group.append(next)
      }
      do {
        let data: Data
        if let originals,
          let local = try EditSession.original(
            in: originals, path: first.path, offset: start, count: end - start)
        {
          data = local
        } else {
          guard originals == nil || first.entry.versioned else {
            throw Failure(L("Cópia local incompleta."))
          }
          data = try await storage.read(
            first.path, entry: first.entry, at: Int64(start), count: end - start, checkVersion: true
          )
        }
        guard data.count == end - start else { throw Failure(L("Leitura incompleta."), 502) }
        for r in group {
          r.continuation.resume(
            returning: group.count == 1
              ? data : data.subdata(in: (r.offset - start)..<(r.end - start)))
        }
      } catch { for r in group { r.continuation.resume(throwing: error) } }
    }
  }
}
