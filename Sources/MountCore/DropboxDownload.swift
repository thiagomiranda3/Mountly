import CMount
import CryptoKit
import Foundation

/// Dropbox accepts a revision as a read path. Keep that revision and the
/// optional content hash together in the local validator so concurrent
/// range requests never splice different snapshots.
struct DropboxVersion: Sendable, Equatable {
  let revision: String
  let hash: String

  init(revision: String, contentHash: String?) throws {
    let digest = contentHash ?? ""
    guard revision.utf8.count <= 128, revision.wholeMatch(of: /[0-9a-fA-F]{9,128}/) != nil,
      contentHash == nil || digest.wholeMatch(of: /[0-9a-f]{64}/) != nil
    else { throw DropboxHTTP.invalid }
    self.revision = revision
    hash = digest
  }

  init(_ entry: Entry) throws {
    let tag = entry.etag
    guard entry.versioned, tag.hasPrefix("\"dbx:"), tag.utf8.count <= 202 else {
      throw DropboxHTTP.invalid
    }
    let fields = tag.dropFirst(5).dropLast().split(separator: ":", omittingEmptySubsequences: false)
    guard fields.count == 2 else { throw DropboxHTTP.invalid }
    try self.init(
      revision: String(fields[0]), contentHash: fields[1].isEmpty ? nil : String(fields[1]))
    guard tag.utf8.elementsEqual(validator.utf8) else { throw DropboxHTTP.invalid }
  }

  var validator: String { "\"dbx:\(revision):\(hash)\"" }
  var argument: String { #"{"path":"rev:\#(revision)"}"# }
}

/// Dropbox hashes the concatenated 32-byte digests of 4 MiB blocks.
/// Hold only the two CryptoKit states, independent of the download size.
struct DropboxDigest {
  private var block = SHA256()
  private var whole = SHA256()
  private var used = 0
  private(set) var recordedBlocks: Data?

  // Only large, user-selected uploads need the block digests again to
  // authenticate each part. At 1 GiB the table takes 8 KiB.
  init(recordBlocks: Bool = false) {
    if recordBlocks { recordedBlocks = Data() }
  }

  mutating func append(_ bytes: UnsafeRawBufferPointer) {
    var offset = 0
    while offset < bytes.count {
      let length = min((4 << 20) - used, bytes.count - offset)
      block.update(
        bufferPointer: UnsafeRawBufferPointer(rebasing: bytes[offset..<(offset + length)]))
      used += length
      offset += length
      if used == 4 << 20 { flush() }
    }
  }

  private mutating func flush() {
    block.finalize().withUnsafeBytes {
      whole.update(bufferPointer: $0)
      recordedBlocks?.append(contentsOf: $0)
    }
    block = SHA256()
    used = 0
  }

  mutating func finishBytes() -> Data {
    if used > 0 { flush() }
    return Data(whole.finalize())
  }

  static func hex(_ bytes: Data) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
  }

  mutating func finish() -> String {
    Self.hex(finishBytes())
  }
}

/// Exactly one synchronous libcurl call owns this object. Check the
/// response metadata before forwarding anything. ReadPipe withholds the
/// final block until the transport and the whole-file checksum both pass.
final class DropboxDownload {
  let version: DropboxVersion
  let range: Range<Int64>
  private let entry: Entry
  private let channel: OpaquePointer
  private let output: ReadPipe?
  private let verifyOnly: Bool
  private let meter: CloudCopyProgress?
  private var digest: DropboxDigest?
  private var accepted = false
  private(set) var rejected = false

  init(
    channel: OpaquePointer, entry: Entry, range: Range<Int64>, output: ReadPipe?,
    verifyOnly: Bool = false, meter: CloudCopyProgress? = nil
  ) throws {
    guard !entry.directory, range.lowerBound >= 0, !range.isEmpty, range.upperBound <= entry.size
    else {
      throw DropboxHTTP.invalid
    }
    self.entry = entry
    self.range = range
    self.output = output
    self.verifyOnly = verifyOnly
    self.meter = meter
    self.channel = channel
    version = try DropboxVersion(entry)
    if !version.hash.isEmpty && range.lowerBound == 0 && range.upperBound == entry.size {
      digest = DropboxDigest()
    }
    if verifyOnly && (output != nil || digest == nil) { throw DropboxHTTP.invalid }
  }

  private struct Metadata: Decodable {
    let rev: String
    let size: Int64
    let contentHash: String?
    enum CodingKeys: String, CodingKey {
      case rev, size
      case contentHash = "content_hash"
    }
  }

  private func matches() -> Bool {
    guard channel_identity_coding(channel) != 0,
      let value = channel_unique_header(channel, "Dropbox-API-Result")
    else { return false }
    let length = strnlen(value, 32 << 10)
    guard length > 0 && length < 32 << 10,
      let meta = try? JSONDecoder().decode(
        Metadata.self, from: Data(bytes: value, count: length)), meta.size == entry.size,
      meta.rev.utf8.elementsEqual(version.revision.utf8),
      version.hash.isEmpty || meta.contentHash == version.hash
    else { return false }
    return true
  }

  func prepare() {
    channel_header(channel, "Dropbox-API-Arg: " + version.argument)
    channel_header(channel, "Content-Length: 0")
    if output != nil || verifyOnly {
      channel_reader(
        channel,
        { context, bytes, count in
          guard let context else { return 0 }
          let transfer = Unmanaged<DropboxDownload>.fromOpaque(context).takeUnretainedValue()
          return transfer.receive(bytes, count) ? 1 : 0
        }, Unmanaged.passUnretained(self).toOpaque(), entry.size)
    } else {
      channel_reader(channel, nil, nil, entry.size)
    }
  }

  private func receive(_ bytes: UnsafePointer<UInt8>?, _ count: Int) -> Bool {
    guard verifyOnly ? !Task.isCancelled : output?.active == true else { return false }
    guard let bytes, count > 0 else {
      meter?.readBytes(0)
      return true
    }
    if !accepted {
      guard matches() else {
        rejected = true
        return false
      }
      accepted = true
    }
    digest?.append(UnsafeRawBufferPointer(start: bytes, count: count))
    meter?.readBytes(count)
    return verifyOnly || output?.receive(bytes, count: count) == true
  }

  func verify(_ data: Data, count: Int) throws {
    guard count == range.count, matches() else { throw DropboxHTTP.changed }
    if output == nil && !verifyOnly {
      guard data.count == count else { throw DropboxHTTP.invalid }
      if digest != nil { data.withUnsafeBytes { digest?.append($0) } }
    } else if !accepted {
      throw DropboxHTTP.invalid
    }
    if var digest, digest.finish() != version.hash { throw DropboxHTTP.changed }
  }
}
