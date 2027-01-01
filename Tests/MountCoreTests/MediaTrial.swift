#if DEBUG || MOUNTLY_BENCH
  import AVFoundation
  import CryptoKit
  import Foundation
  import ImageIO
  import Synchronization
  import Testing

  @testable import MountCore

  private struct VideoSample: Equatable {
    let count: Int
    let digest: Data
  }

  private func readVideo(_ url: URL) async throws -> VideoSample {
    let media = AVURLAsset(url: url)
    let track = try #require(try await media.loadTracks(withMediaType: .video).first)
    let reader = try AVAssetReader(asset: media)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    let samples = reader.outputProvider(for: output)
    try reader.start()
    var digest = SHA256()
    var count = 0
    while let sample = try await samples.next() {
      let data = try sample.withUnsafeSampleBuffer { buffer -> Data in
        // AVAssetReader may emit a discontinuity marker with no media samples.
        if CMSampleBufferGetNumSamples(buffer) == 0 { return Data() }
        guard let block = CMSampleBufferGetDataBuffer(buffer) else {
          throw Failure("Missing video data")
        }
        let length = CMBlockBufferGetDataLength(block)
        guard length > 0, length <= 8 << 20 else { throw Failure("Invalid video buffer") }
        var result = Data(count: length)
        let status = result.withUnsafeMutableBytes { raw in
          CMBlockBufferCopyDataBytes(
            block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
        }
        guard status == kCMBlockBufferNoErr else { throw Failure("Truncated video buffer") }
        return result
      }
      if data.isEmpty { continue }
      withUnsafeBytes(of: UInt64(data.count).bigEndian) { digest.update(bufferPointer: $0) }
      digest.update(data: data)
      count += 1
    }
    guard reader.status == .completed else { throw Failure("Incomplete video") }
    return VideoSample(count: count, digest: Data(digest.finalize()))
  }

  @MainActor private func playVideo(_ url: URL) async throws {
    let item = AVPlayerItem(url: url)
    let frames = AVPlayerItemVideoOutput(pixelBufferAttributes: CVPixelBufferAttributes())
    frames.suppressesPlayerRendering = true
    item.add(frames)
    let player = AVPlayer(playerItem: item)
    player.isMuted = true
    player.automaticallyWaitsToMinimizeStalling = false
    defer {
      player.pause()
      player.replaceCurrentItem(with: nil)
      item.remove(frames)
    }
    let start = ContinuousClock.now
    player.playImmediately(atRate: 1)
    var count = 0
    var first: Duration?
    while start.duration(to: .now) < .seconds(30) {
      if item.status == .failed { throw Failure("Playback failed") }
      let time = player.currentTime()
      if frames.hasNewPixelBuffer(forItemTime: time),
        frames.pixelBufferAndDisplayTime(forItemTime: time).pixelBuffer != nil
      {
        if first == nil { first = start.duration(to: .now) }
        count += 1
      }
      if time.seconds >= 6 { break }
      try await Task.sleep(for: .milliseconds(20))
    }
    let latency = try #require(first)
    try #require(count >= 24 && player.currentTime().seconds >= 6)
    print("PLAY samples", count, "first", latency, "time", player.currentTime().seconds)
  }

  @MainActor private func preview(_ url: URL, cancel: Bool, marker: URL) async throws {
    let asset = AVURLAsset(url: url)
    let frames = AVAssetImageGenerator(asset: asset)
    frames.requestedTimeToleranceBefore = .zero
    frames.requestedTimeToleranceAfter = .zero
    frames.maximumSize = CGSize(width: 320, height: 180)
    if cancel {
      let times = (0..<16).map { CMTime(seconds: Double($0 * 2 + 1), preferredTimescale: 600) }
      let images = frames.images(for: times)
      let consumer = Task {
        var generated = 0
        for await image in images {
          if case .success = image { generated += 1 }
        }
        return generated
      }
      for _ in 0..<500 {
        if FileManager.default.fileExists(atPath: marker.path) { break }
        try await Task.sleep(for: .milliseconds(10))
      }
      try #require(FileManager.default.fileExists(atPath: marker.path))
      let start = ContinuousClock.now
      frames.cancelAllCGImageGeneration()
      consumer.cancel()
      let completed = await consumer.value
      print("CANCEL returned", start.duration(to: .now), "frames delivered", completed)
      try #require(completed < times.count)
      return
    }
    for second in [1, 28, 4, 31, 11] {
      let request = CMTime(seconds: Double(second), preferredTimescale: 600)
      let result = try await frames.image(at: request)
      try #require(
        result.actualTime == request && result.image.width == 320 && result.image.height == 180)
    }
  }

  private func runMedia(
    _ key: String, name: String, root: URL, port: Int, original: VideoSample
  ) async throws {
    let fields = key.split(separator: "-")
    var p = Profile()
    p.kind = .s3
    p.host = "127.0.0.1"
    p.port = port
    p.bucket = "mountly-media"
    p.name = "Movie-" + String(UUID().uuidString.prefix(7))
    p.user = "fixture"
    p.allowPlain = true
    p.localDisk = true
    p.hideLocalDisk = true
    p.readOnly = true
    let size = try #require(Int(fields[0]))
    let client = try Storage(
      Account(p, secret: "test-only"), blockKiB: size, cache: BlockCache(root: root))
    let ranges = Mutex([[Int64]]())
    client.readActivity.observeRanges { path, offset, count in
      if path == name {
        ranges.withLock { $0.append([offset, offset + Int64(count)]) }
      }
    }
    let bridge = try await Bridge.local(client)
    let point = try await Mount.attach(bridge, base: root.appendingPathComponent("Views"))
    do {
      let url = point.appendingPathComponent(name)
      let marker = root.appendingPathComponent(key + ".started")
      let start = ContinuousClock.now
      switch fields[1] {
      case "scan":
        let result = try await readVideo(url)
        try #require(result == original)
        print("VIDEO compressed samples with identical SHA-256", result.count)
      case "play":
        try await playVideo(url)
      case "seek", "cancel":
        try await preview(url, cancel: fields[1] == "cancel", marker: marker)
      case "quicklook":
        let destination = root.appendingPathComponent(key)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        try await Mount.launch(
          "/usr/bin/qlmanage",
          [
            "-t", "-s", "512", "-o", destination.path, url.path,
          ])
        let output = try FileManager.default.contentsOfDirectory(
          at: destination, includingPropertiesForKeys: nil)
        let png = try #require(output.first { $0.pathExtension == "png" })
        let source = try #require(CGImageSourceCreateWithURL(png as CFURL, nil))
        let thumbnail = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        try #require(thumbnail.width >= 160 && thumbnail.height >= 90)
      default: throw Failure("Invalid media test case")
      }
      let elapsed = start.duration(to: .now).components
      let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
      let stopped = await client.statistics()
      var settled = stopped
      let deadline = ContinuousClock.now + .seconds(8)
      repeat {
        try await Task.sleep(for: .milliseconds(750))
        let current = await client.statistics()
        if current.bytes == settled.bytes && current.requests == settled.requests { break }
        try #require(ContinuousClock.now < deadline)
        settled = current
      } while true
      try await Task.sleep(for: .milliseconds(750))
      let quiet = await client.statistics()
      #expect(quiet.bytes == settled.bytes && quiet.requests == settled.requests)
      #expect(quiet.volumeBytes <= quiet.volumeLimit)
      let reads = ranges.withLock { $0 }
      let report: [String: Any] = [
        "ranges": reads, "seconds": seconds, "bytes": quiet.bytes,
        "tail": quiet.bytes - stopped.bytes, "memory": quiet.volumeBytes,
        "hits": quiet.memoryHits, "volumeLimit": quiet.volumeLimit,
      ]
      try JSONSerialization.data(withJSONObject: report).write(
        to: root.appendingPathComponent(key + ".json"))
      print("PASS video", key, "seconds", seconds, "tail bytes", quiet.bytes - stopped.bytes)
    } catch {
      try await Mount.ejectImage(point, owner: bridge)
      bridge.stop()
      throw error
    }
    try await Mount.ejectImage(point, owner: bridge)
    bridge.stop()
    rmdir(point.path)
  }

  @Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_MEDIA_ROOT"] != nil))
  func mediaTrial() async throws {
    let env = ProcessInfo.processInfo.environment
    let root = URL(filePath: try #require(env["MOUNTLY_MEDIA_ROOT"]), directoryHint: .isDirectory)
    let port = try #require(Int(env["MOUNTLY_MEDIA_PORT"] ?? ""))
    let names = try JSONDecoder().decode(
      [String: String].self, from: Data(contentsOf: root.appendingPathComponent("files.json")))
    let original = try await readVideo(root.appendingPathComponent("sample.mp4"))
    try #require(original.count == 36 * 24)
    for key in names.keys.sorted() {
      try await runMedia(key, name: names[key]!, root: root, port: port, original: original)
    }
  }
#endif
