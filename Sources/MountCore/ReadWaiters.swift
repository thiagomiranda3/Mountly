import CMount
import Synchronization

/// A registry owns no sockets. Each channel stays on its serial queue
/// and unregisters synchronously before it can be disconnected or reused.
struct ReadWaiters: ~Copyable, Sendable {
  struct Waiting: @unchecked Sendable {
    let handle: OpaquePointer
  }
  private let active = Mutex<[Waiting]>([])

  private func add(_ handle: OpaquePointer) {
    active.withLock { $0.append(Waiting(handle: handle)) }
  }

  private func remove(_ handle: OpaquePointer) {
    active.withLock { $0.removeAll { $0.handle == handle } }
  }

  #if DEBUG
    var count: Int { active.withLock { $0.count } }
  #endif

  func wake() {
    active.withLock { requests in
      for request in requests { channel_wake(request.handle) }
    }
  }

  private struct Watch {
    let session: Storage.ReadSession?
    let control: DownloadControl?
    let pipe: ReadPipe?

    var stopped: Bool {
      if let session, session.generation != session.owner.sessionGeneration { return true }
      if let pipe, !pipe.active || Task.isCancelled { return true }
      do {
        try control?.checkCancelled()
        return false
      } catch { return true }
    }
  }

  /// Both pointers are valid only for the synchronous channel_run. A
  /// cancellation before registration is caught by the first stop check.
  static func run(
    _ handle: OpaquePointer, session: Storage.ReadSession?, control: DownloadControl?,
    pipe: ReadPipe? = nil, transfer: () -> Int32
  ) -> Int32 {
    guard session != nil || pipe != nil || control != nil else { return transfer() }
    session?.owner.readWaiters.add(handle)
    control?.readWaiters.add(handle)
    pipe?.readWaiters.add(handle)
    defer {
      pipe?.readWaiters.remove(handle)
      control?.readWaiters.remove(handle)
      session?.owner.readWaiters.remove(handle)
    }
    return withUnsafePointer(to: Watch(session: session, control: control, pipe: pipe)) { watch in
      channel_stop_when(
        handle,
        { context in
          guard let context else { return 1 }
          return context.assumingMemoryBound(to: Watch.self).pointee.stopped ? 1 : 0
        }, UnsafeMutableRawPointer(mutating: watch))
      defer { channel_stop_when(handle, nil, nil) }
      return transfer()
    }
  }
}
