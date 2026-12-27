import Foundation

/// One control per explicit download. Parking the continuation releases the
/// volume queue, so a paused copy does not stall Finder or the idle timer.
package final class DownloadControl: @unchecked Sendable {
  private let lock = NSLock()
  private var paused = false, cancelled = false
  private var waiter: CheckedContinuation<Void, Never>?
  package init() {}
  fileprivate func checkReading() throws {
    try Task.checkCancellation()
    try lock.withLock {
      if cancelled { throw CancellationError() }
      if paused { throw Paused() }
    }
  }
  package func pause() { lock.withLock { paused = true } }
  package func resume() { wake(cancel: false) }
  package func cancel() { wake(cancel: true) }
  private func wake(cancel: Bool) {
    let blocked = lock.withLock {
      cancelled = cancelled || cancel
      paused = false
      defer { waiter = nil }
      return waiter
    }
    blocked?.resume()
  }
  func checkpoint() async throws {
    try Task.checkCancellation()
    if lock.withLock({ paused && !cancelled }) {
      await withTaskCancellationHandler {
        await withCheckedContinuation { c in
          let ready = lock.withLock {
            if !paused || cancelled { return true }
            waiter = c
            return false
          }
          if ready { c.resume() }
        }
      } onCancel: {
        self.cancel()
      }
    }
    if lock.withLock({ cancelled }) { throw CancellationError() }
    try Task.checkCancellation()
  }
}

private struct Paused: Error {}

extension Storage {
  @concurrent package func download(
    _ path: String, to dest: URL, control: DownloadControl,
    progress: @Sendable (Int64, Int64) async -> Void
  ) async throws {
    try await download(path, to: dest, control: control, batchEntry: nil, progress: progress)
  }
  // A batch writes to private staging. Its caller checks a fresh listing
  // before and after the whole group, before exposing any staged file.
  @concurrent func download(
    _ path: String, to dest: URL, control: DownloadControl, batchEntry: Entry?,
    progress: @Sendable (Int64, Int64) async -> Void
  ) async throws {
    let fm = FileManager.default
    let dir = dest.deletingLastPathComponent()
    guard dest.isFileURL, !fm.fileExists(atPath: dest.path) else {
      throw Failure(L("Escolha um nome novo para a cópia."))
    }
    try await control.checkpoint()
    if batchEntry == nil { refresh() }
    let entry = try await stat(path)
    if let batchEntry, entry != batchEntry {
      throw Failure(L("Arquivo modificado durante a cópia."), 412)
    }
    guard !entry.directory else { throw Failure(L("Selecione um arquivo.")) }
    if let free = try dir.resourceValues(forKeys: [.volumeAvailableCapacityKey])
      .volumeAvailableCapacity,
      entry.size > Int64(free)
    {
      throw Failure(L("Espaço insuficiente no Mac."), 507)
    }
    let temp = dir.appendingPathComponent(".Mountly-\(UUID().uuidString).partial")
    let fd = Darwin.open(temp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard fd >= 0 else { throw Failure(L("Não foi possível criar a cópia local.")) }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer {
      try? file.close()
      try? fm.removeItem(at: temp)
    }
    var pos: Int64 = 0
    var last = ContinuousClock.now
    await progress(0, entry.size)
    while pos < entry.size {
      try await control.checkpoint()
      do {
        try await consume(path, entry: entry, range: pos..<entry.size) { bytes in
          try control.checkReading()
          try file.write(contentsOf: bytes)
          pos += Int64(bytes.count)
          if last.duration(to: .now) >= .milliseconds(200) || pos == entry.size {
            await progress(pos, entry.size)
            last = .now
          }
        }
      } catch is Paused {
        // Release the producer and connection for long pauses. Resume only
        // if a fresh listing still matches the original source.
        try await control.checkpoint()
        refresh()
        guard try await stat(path) == entry else {
          throw Failure(L("Arquivo modificado durante a cópia."), 412)
        }
      }
    }
    try await control.checkpoint()
    try file.synchronize()
    try file.close()
    if batchEntry == nil { refresh() }
    guard pos == entry.size, try await stat(path) == entry else {
      throw Failure(L("Arquivo modificado durante a cópia."), 412)
    }
    if batchEntry == nil && !entry.versioned && profile.kind != .demo {
      // A timestamp and length cannot detect a splice across a pause or
      // a reconnect. Batch downloads are verified by EditSession instead.
      try await control.checkpoint()
      guard try await Data(verifyUpload(path, entry: entry)) == fileDigest(temp) else {
        throw Failure(L("Arquivo modificado durante a cópia."), 412)
      }
      refresh()
      guard try await stat(path) == entry else {
        throw Failure(L("Arquivo modificado durante a cópia."), 412)
      }
    }
    try await control.checkpoint()
    try fm.moveItem(at: temp, to: dest)
  }
}
