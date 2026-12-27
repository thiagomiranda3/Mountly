import CoreServices
import Foundation

/// A live, per-mount stream. Never replay pre-existing drafts or infer uploads
/// from a directory scan after an event gap.
package final class DiskEvents {
  private final class Sink: Sendable {
    let root: String
    let deliver: @Sendable (Set<String>?) -> Void
    init(_ point: URL, _ callback: @escaping @Sendable (Set<String>?) -> Void) {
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
          | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemCloned)
      var result = Set<String>()
      for i in 0..<n {
        let flag = flags[i]
        if flag & lost != 0 {
          deliver(nil)
          return
        }
        guard flag & changes != 0, flag & UInt32(kFSEventStreamEventFlagItemIsFile) != 0,
          let value = String(validatingCString: names[i]), value.hasPrefix(root)
        else { continue }
        let path = String(value.dropFirst(root.count))
        if Self.eligible(path) { result.insert(path) }
        if result.count > 512 {
          deliver(nil)
          return
        }
      }
      if !result.isEmpty { deliver(result) }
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
  private let stream: FSEventStreamRef
  package init(_ url: URL, receive: @escaping @Sendable (Set<String>?) -> Void) throws {
    let sink = Sink(url, receive)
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
        0.3, flags)
    else { throw failure }
    FSEventStreamSetDispatchQueue(ref, DispatchQueue(label: "Mountly.events", qos: .utility))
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
