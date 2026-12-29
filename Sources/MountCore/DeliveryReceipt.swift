import CryptoKit
import Foundation

/// One durable intent for the current S3 object. A copied receipt or a
/// different local file with the same bytes cannot authorize cleanup.
struct DeliveryReceipt {
  private static let name = "publication.plist"

  private struct Body: Codable {
    let identity: Data
    let index: Int
    let digest: Data
    let marker: CopyNode
    let payload: CopyStamp
    let volume: UUID?
  }
  private struct Envelope: Codable {
    let body: Data
    let checksum: Data
  }

  private let progress: CopyProgress
  private let body: Body
  var index: Int { body.index }
  var digest: Data { body.digest }

  private static func encode(_ body: Body) throws -> Data {
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    let data = try encoder.encode(body)
    return try encoder.encode(Envelope(body: data, checksum: Data(SHA256.hash(data: data))))
  }

  static func start(
    _ index: Int, digest: Data, payload: CopyStamp, target: BatchTarget, in batch: FolderCopy
  ) throws -> Self {
    try batch.validate()
    guard digest.count == 32 else { throw CopyNode.changed }
    let volume = CopyVolume(at: batch.root, device: payload.node.device)
    func body(_ marker: CopyNode) -> Body {
      Body(
        identity: batch.identity, index: index, digest: digest, marker: marker, payload: payload,
        volume: volume.uuid)
    }
    let progress = try CopyProgress.write(
      in: batch.rootDescriptor, replacing: nil, name: name, durable: true
    ) { node in
      try encode(body(node))
    } validate: {
      try batch.validate()
      guard try target.current() == payload else { throw CopyNode.changed }
    }
    return Self(progress: progress, body: body(progress.stamp.node))
  }

  static func read(in batch: FolderCopy, count: Int) throws -> Self? {
    try batch.validate()
    if try FolderCopy.info(batch.root.appendingPathComponent(name)) == nil { return nil }
    let saved = try CopyProgress.read(in: batch.rootDescriptor, name: name)
    let decoder = PropertyListDecoder()
    guard let envelope = try? decoder.decode(Envelope.self, from: saved.data),
      Data(SHA256.hash(data: envelope.body)) == envelope.checksum,
      let body = try? decoder.decode(Body.self, from: envelope.body),
      body.identity == batch.identity, (0..<count).contains(body.index),
      body.digest.count == 32, body.payload.node.device == body.marker.device,
      CopyVolume(at: batch.root, device: saved.stamp.node.device)
        .matches(body.marker, volume: body.volume, current: saved.stamp.node)
    else { throw CopyNode.changed }
    return Self(progress: saved, body: body)
  }

  /// A lost response may leave a marker for a later entry while earlier
  /// entries are rechecked. Never remove it on behalf of an earlier file.
  static func validate(_ pending: Self?, in batch: FolderCopy) throws {
    try batch.validate()
    if let pending {
      try pending.progress.validate(in: batch.rootDescriptor, name: name)
    } else if try FolderCopy.info(batch.root.appendingPathComponent(name)) != nil {
      throw CopyNode.changed
    }
  }

  func matches(_ local: CopyStamp) -> Bool {
    // read() already checked the marker's volume (including after remount).
    let file = body.payload
    return local.node.device == progress.stamp.node.device
      && local.node.inode == file.node.inode && local.node.birth == file.node.birth
      && local.node.nanos == file.node.nanos && local.modified == file.modified
      && local.changed == file.changed && local.nanos == file.nanos
  }

  func retire(in batch: FolderCopy) throws {
    try Self.validate(self, in: batch)
    try progress.stamp.remove(Self.name, in: batch.rootDescriptor)
  }
}
