import CoreServices
import Foundation

/// A live, per-mount stream. Never replay pre-existing drafts or infer uploads
/// from a directory scan after an event gap.
/// The stream is immutable after start. Separate queues deliver callbacks
/// and serialize explicit flushes. Both the stream and its callback context
/// remain alive until the last flush has finished.
package final class DiskEvents: @unchecked Sendable {
  package struct Batch: Sendable {
    // Deletions and directory renames count towards a burst, but can never
    // nominate an upload. Only direct file writes can do that.
    package var writes = Set<String>()
    package var touched = Set<String>()
  }
  private final class Sink: Sendable {
    let root: String
    let includeAttributes: Bool
    let deliver: @Sendable (Batch?) -> Void
    init(_ point: URL, includeAttributes: Bool, _ callback: @escaping @Sendable (Batch?) -> Void) {
      self.includeAttributes = includeAttributes
      root = point.resolvingSymlinksInPath().standardizedFileURL.path + "/"
      deliver = callback
    }
    func receive(
      _ n: Int, _ paths: UnsafeMutableRawPointer,
      _ flags: UnsafePointer<FSEventStreamEventFlags>
    ) {
      let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
      let lost = UInt32(
        kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
          | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged)
      let changes = UInt32(
        kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemModified
          | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemCloned
          | (includeAttributes ? kFSEventStreamEventFlagItemXattrMod : 0))
      let removed = UInt32(kFSEventStreamEventFlagItemRemoved)
      let renamed = UInt32(kFSEventStreamEventFlagItemRenamed)
      var result = Batch()
      for i in 0..<n {
        let flag = flags[i]
        if flag & lost != 0 {
          deliver(nil)
          return
        }
        let file = flag & UInt32(kFSEventStreamEventFlagItemIsFile) != 0
        let monitored = file ? changes | removed : renamed | removed
        guard flag & monitored != 0,
          let value = String(validatingCString: names[i]),
          let path = value.relativeLocalPath(to: root), Self.eligible(path)
        else { continue }
        result.touched.insert(path)
        if file && flag & changes != 0 { result.writes.insert(path) }
        if result.touched.count >= 512 {
          // Already above the pause threshold. Keep a bounded review sample.
          deliver(result)
          return
        }
      }
      if !result.touched.isEmpty { deliver(result) }
    }

    static func eligible(_ path: String) -> Bool {
      guard !path.isEmpty, let parts = try? pathParts(path), parts.joined(separator: "/") == path
      else { return false }
      return parts.allSatisfy {
        let name = $0.lowercased()
        return !DiskEvents.packageName(name) && !name.hasPrefix(".") && !name.hasPrefix("~")
          && !name.hasSuffix("~")
          && !name.hasPrefix("mountly-backup-") && !name.hasPrefix("mountly-upload-")
          && ![
            ".tmp", ".temp", ".part", ".partial", ".crdownload", ".download", ".swp", ".lock",
            ".lck",
          ].contains(where: name.hasSuffix)
          && !name.contains(".sb-")
      }
    }
  }

  // Packages are multi-file documents. Sending a single component can
  // leave an unusable document on the server.
  static func packageName(_ name: String) -> Bool {
    let lower = name.lowercased()
    return [
      ".app", ".pages", ".numbers", ".key", ".rtfd", ".photoslibrary", ".bundle",
      ".playground", ".xcodeproj", ".sparsebundle", ".vmwarevm",
    ].contains(where: lower.hasSuffix)
  }
  package static func eligible(_ path: String) -> Bool { Sink.eligible(path) }
  private static let latency = Duration.milliseconds(300)
  private let stream: FSEventStreamRef
  private let delivery = DispatchQueue(label: "Mountly.events", qos: .utility)
  private let drain = DispatchQueue(label: "Mountly.events.flush", qos: .utility)

  // Flush delayed callbacks only on demand. Doing this on the event delivery
  // queue itself would wait for work that cannot start.
  @concurrent package func flushForEjection(since request: ContinuousClock.Instant) async throws {
    // FlushSync alone can return before the daemon has even received the
    // write. Allow one delivery window, overlapping the other checks.
    try await Task.sleep(until: request + Self.latency, clock: .continuous)
    try await withTaskExecutorPreference(drain) {
      try Task.checkCancellation()
      FSEventStreamFlushSync(stream)
    }
    try await withTaskExecutorPreference(delivery) { try Task.checkCancellation() }
  }

  package init(
    _ url: URL, includeAttributes: Bool = false, receive: @escaping @Sendable (Batch?) -> Void
  ) throws {
    let sink = Sink(url, includeAttributes: includeAttributes, receive)
    defer { withExtendedLifetime(sink) {} }
    var context = FSEventStreamContext(
      version: 0, info: Unmanaged.passUnretained(sink).toOpaque(),
      retain: { UnsafeRawPointer(Unmanaged<Sink>.fromOpaque($0!).retain().toOpaque()) },
      release: { Unmanaged<Sink>.fromOpaque($0!).release() }, copyDescription: nil)
    let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot)
    let failure = Failure(L("Não foi possível observar o disco. Use o envio manual."))
    guard
      let ref = FSEventStreamCreate(
        nil,
        { _, info, count, paths, flags, _ in
          guard let info else { return }
          Unmanaged<Sink>.fromOpaque(info).takeUnretainedValue().receive(count, paths, flags)
        }, &context, [sink.root] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
        Self.latency / .seconds(1), flags)
    else { throw failure }
    FSEventStreamSetDispatchQueue(ref, delivery)
    guard FSEventStreamStart(ref) else {
      FSEventStreamInvalidate(ref)
      FSEventStreamRelease(ref)
      throw failure
    }
    stream = ref
  }
  deinit {
    FSEventStreamStop(stream)
    FSEventStreamInvalidate(stream)
    FSEventStreamRelease(stream)
  }
}
