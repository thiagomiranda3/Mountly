import Foundation

/// One instance per writable WebDAVFS mount. A sequential PUT can leave
/// the original reservation's size (zero) cached even after a full GET.
/// Invalidate only after publishing the bytes and before acknowledging
/// the PUT. Never wait on a mount syscall on an HTTP or Swift worker.
actor FinderWriteRefresh {
  private typealias Reply = CheckedContinuation<Bool, Never>
  private let operation: @Sendable () -> Bool
  private let limit: Duration
  private var active = [Reply]()
  private var queued = [Reply]()
  private var timeout: Task<Void, Never>?

  init(point: URL, source: URL, volume: MountTable.Volume) {
    self.init(limit: .milliseconds(150)) {
      guard volume.webDAV(source, readOnly: false) else { return false }
      let fd = Darwin.open(point.path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { return false }
      defer { Darwin.close(fd) }
      var info = statfs()
      guard fstatfs(fd, &info) == 0, MountTable.identity(info) == volume else { return false }
      // WEBDAVIOC_INVALIDATECACHES = _IO('w', 1) in Apple's webdav.h.
      // Use the verified descriptor, never a second lookup by path.
      let command = UInt(IOC_VOID) | (UInt(UInt8(ascii: "w")) << 8) | 1
      return ffsctl(fd, command, nil, 0) == 0
    }
  }

  init(limit: Duration, operation: @escaping @Sendable () -> Bool) {
    self.limit = limit
    self.operation = operation
  }

  #if DEBUG
    var waitingCount: Int { queued.count }
    var idle: Bool { timeout == nil }
  #endif

  func run() async -> Bool {
    // One stalled syscall must not accumulate more workers or replies.
    if timeout != nil && active.isEmpty { return false }
    return await withCheckedContinuation { reply in
      queued.append(reply)
      if timeout == nil { begin() }
    }
  }

  // A write that completes after a pass starts needs a fresh pass. All
  // such writes can share the next one. Each caller waits at most two
  // deadlines. An idle mount owns neither a worker nor a timer.
  private func begin() {
    active = queued
    queued = []
    // An application may be waiting synchronously for our HTTP reply on
    // the cooperative pool. Resume on the same executor as Bridge.serve.
    let deadline = ContinuousClock.now + limit
    timeout = Task(executorPreference: Bridge.requests) {
      await self.expire(at: deadline)
    }
    DispatchQueue.global(qos: .userInitiated).async { [operation] in
      let result = operation()
      Task(executorPreference: Bridge.requests) { await self.finish(result) }
    }
  }

  private func expire(at deadline: ContinuousClock.Instant) async {
    try? await Task.sleep(until: deadline, clock: .continuous)
    guard !Task.isCancelled else { return }
    for reply in active { reply.resume(returning: false) }
    for reply in queued { reply.resume(returning: false) }
    active = []
    queued = []
  }

  private func finish(_ result: Bool) {
    timeout?.cancel()
    timeout = nil
    for reply in active { reply.resume(returning: result) }
    active = []
    if !queued.isEmpty { begin() }
  }
}
