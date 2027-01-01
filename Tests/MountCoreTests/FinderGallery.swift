#if DEBUG || MOUNTLY_BENCH
  import Foundation
  import Synchronization
  import Testing

  @testable import MountCore

  private final class GalleryMeter: Sendable {
    let video = Mutex([[Int64]]())
    let data = Mutex([String: Int64]())
  }

  private struct MountedGallery {
    let bridge: Bridge
    let point: URL
    let meter: GalleryMeter
    let variant: String
  }

  /// Opt-in Finder and system indexing lab. No interaction with the user's
  /// pasteboard, preferences or Spotlight index settings.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_GALLERY_ROOT"] != nil))
  func finderGallery() async throws {
    let env = ProcessInfo.processInfo.environment
    let root = URL(filePath: try #require(env["MOUNTLY_GALLERY_ROOT"]), directoryHint: .isDirectory)
    let port = try #require(Int(env["MOUNTLY_GALLERY_PORT"] ?? ""))
    let count = try #require(Int(env["MOUNTLY_GALLERY_COUNT"] ?? ""))
    let seconds = try #require(Int(env["MOUNTLY_GALLERY_SECONDS"] ?? ""))
    try #require(root.lastPathComponent.hasPrefix("mountly-gallery-"))
    try #require((1...36000).contains(count) && (10...7200).contains(seconds))
    try Demo.pdf.write(to: root.appendingPathComponent("page.pdf"), options: .withoutOverwriting)
    let fm = FileManager.default
    var galleries = [MountedGallery]()
    var failure: Error?
    do {
      let nonce = String(UUID().uuidString.prefix(6))
      var manifest = [String: String]()
      for variant in ["Hidden", "Visible"] {
        var p = Profile()
        p.name = variant + "-" + nonce
        p.kind = .s3
        p.bucket = "mountly-gallery"
        p.root = variant
        p.port = port
        p.host = "127.0.0.1"
        p.user = "fixture"
        p.allowPlain = true
        p.localDisk = true
        p.readOnly = true
        p.hideLocalDisk = variant == "Hidden"
        let client = try Storage(
          Account(p, secret: "test-only"), blockKiB: 0, cache: BlockCache(root: root))
        let meter = GalleryMeter()
        client.readActivity.observeRanges { path, offset, bytes in
          if path == "Video.mp4" {
            meter.video.withLock { $0.append([offset, offset + Int64(bytes)]) }
          }
          let kind = String(path.split(separator: ".").last ?? "")
          meter.data.withLock { $0[kind, default: 0] += Int64(bytes) }
        }
        let bridge = try await Bridge.local(client)
        let point = try await Mount.attach(bridge, base: root.appendingPathComponent("Views"))
        let gallery = MountedGallery(
          bridge: bridge, point: point, meter: meter, variant: variant)
        galleries.append(gallery)
        var flags = statfs()
        try #require(statfs(point.path, &flags) == 0)
        try #require((flags.f_flags & UInt32(MNT_DONTBROWSE) != 0) == (variant == "Hidden"))
        let index = try await bridge.storage.list("Catalog")
        try #require(index.count == count)
        manifest[variant] = point.path
      }
      try JSONEncoder().encode(manifest).write(
        to: root.appendingPathComponent("ready.json"), options: .atomic)
      let until = ContinuousClock.now + .seconds(seconds)
      while ContinuousClock.now < until
        && !fm.fileExists(atPath: root.appendingPathComponent("finish").path)
      {
        try await Task.sleep(for: .seconds(1))
      }
    } catch { failure = error }
    for gallery in galleries.reversed() {
      do {
        try await Mount.ejectImage(gallery.point, owner: gallery.bridge)
        gallery.bridge.stop()
        rmdir(gallery.point.path)
        let stats = await gallery.bridge.storage.statistics()
        let results: [String: Any] = [
          "delivered": gallery.meter.data.withLock { $0 },
          "video": gallery.meter.video.withLock { $0 },
          "requests": stats.requests, "bytes": stats.bytes,
          "memory": stats.volumeBytes, "limit": stats.volumeLimit,
        ]
        try JSONSerialization.data(withJSONObject: results).write(
          to: root.appendingPathComponent(gallery.variant + ".json"), options: .withoutOverwriting)
      } catch { if failure == nil { failure = error } }
    }
    if let failure { throw failure }
  }
#endif
