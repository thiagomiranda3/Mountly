import CMount
import Foundation

/// libcurl can return a complete directory in one response. Spool bounded
/// chunks to an unlinked local file. Do not parse or expose a partial response.
final class CatalogTransfer {
  static let receiver: receive_fn = { context, ptr, count in
    guard let context else { return 0 }
    let owner = Unmanaged<CatalogTransfer>.fromOpaque(context).takeUnretainedValue()
    do {
      try owner.receive(ptr, count: count)
      return 1
    } catch {
      if owner.failure == nil { owner.failure = error }
      return 0
    }
  }
  static let chunk = 256 << 10
  static let limit = 512 << 20
  let file: CatalogFile
  let base: URL?
  let check: () throws -> Void
  private var data = Data()
  private var slices = [CatalogFile.Slice]()
  private(set) var failure: Error?
  private let deadline = ContinuousClock.now + .seconds(900)
  private var tail = Data()
  private var total = 0

  init(base: URL?, keepFree: Int64, check: @escaping () throws -> Void) throws {
    self.file = try CatalogFile(keepFree: keepFree, limit: Self.limit)
    self.base = base
    self.check = check
    data.reserveCapacity(Self.chunk)
  }

  func receive(_ bytes: UnsafePointer<UInt8>?, count: Int) throws {
    try check()
    if let failure { throw failure }
    guard !completed, .now < deadline, count >= 0 else {
      throw Failure(L("Listagem incompleta."), 502)
    }
    guard count > 0 else { return }
    guard let bytes else { throw Failure(L("Listagem incompleta."), 502) }
    guard count <= Self.limit - total else { throw Self.excess }
    total += count
    var index = 0
    while index < count {
      let length = min(count - index, Self.chunk - data.count)
      data.append(bytes + index, count: length)
      index += length
      if data.count == Self.chunk { try flush() }
    }
  }

  static var excess: Failure {
    Failure(L("A listagem da pasta excede 512 MiB. Escolha uma subpasta."), 413)
  }

  private func flush() throws {
    guard !data.isEmpty else { return }
    if base != nil {
      // Check even a declaration split across two disk blocks. Reject
      // NULs just as the non-streaming WebDAV decoder does.
      let marker = Data("<!DOCTYPE".utf8)
      guard !data.contains(0), data.range(of: marker) == nil,
        (tail + data.prefix(marker.count - 1)).range(of: marker) == nil
      else { throw Failure(L("XML inválido.")) }
      tail = Data(data.suffix(marker.count - 1))
    }
    slices.append(try file.append(data))
    data.removeAll(keepingCapacity: true)
  }

  private var completed = false
  func complete(count: Int) throws {
    try check()
    if let failure { throw failure }
    guard !completed, total == count else { throw Failure(L("Listagem incompleta."), 502) }
    try flush()
    completed = true
  }
  func body(clock: Listing.UnixClock? = nil) throws -> CatalogBody {
    guard completed else { throw Failure(L("Listagem incompleta."), 502) }
    return CatalogBody(file: file, slices: slices, base: base, clock: clock)
  }
}

struct CatalogBody: Sendable {
  let file: CatalogFile
  let slices: [CatalogFile.Slice]
  let base: URL?
  let clock: Listing.UnixClock?
  func batches(in path: String, _ receive: @escaping ([Entry]) throws -> Void) throws {
    if let base {
      let stream = CatalogStream(self)
      let parser = XMLParser(stream: stream)
      let listing = DAVListing(base: base, folder: path, remaining: nil)
      do {
        try listing.parse(parser, batches: receive)
      } catch { throw stream.streamError ?? error }
      if let problem = stream.streamError { throw problem }
      guard stream.exhausted else { throw CatalogFile.damaged }
    } else {
      let clock = clock ?? Listing.UnixClock()
      var buffer = Data()
      for slice in slices {
        try Task.checkCancellation()
        buffer += try file.read(slice)
        if let split = buffer.lastIndex(of: 10) {
          let block = Data(buffer[...split])
          buffer = Data(buffer[(split + 1)...])
          try receive(Listing.unix(block, in: path, clock: clock))
        }
        guard buffer.count <= 65_536 else { throw Failure(L("Formato de listagem incompatível.")) }
      }
      guard buffer.isEmpty else { throw Failure(L("Listagem incompleta."), 502) }
    }
  }
}

/// XMLParser consumes one verified slice at a time. Never map the whole
/// multistatus, and never turn a disk read error into an ordinary EOF.
private final class CatalogStream: InputStream {
  private let body: CatalogBody
  private var block = Data()
  private var next = 0
  private var offset = 0
  private var problem: Error?
  private var state: Stream.Status = .notOpen
  var exhausted: Bool { next == body.slices.count && offset == block.count }
  override var streamStatus: Stream.Status { state }
  override var streamError: Error? { problem }
  override var hasBytesAvailable: Bool { !exhausted && problem == nil }
  init(_ body: CatalogBody) {
    self.body = body
    super.init(data: Data())
  }
  override func open() { state = .open }
  override func close() { state = .closed }
  override func getBuffer(
    _ buffer: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>,
    length len: UnsafeMutablePointer<Int>
  ) -> Bool { false }
  override func read(_ buffer: UnsafeMutablePointer<UInt8>, maxLength len: Int) -> Int {
    guard problem == nil else { return -1 }
    if exhausted {
      state = .atEnd
      return 0
    }
    do {
      try Task.checkCancellation()
      if offset == block.count {
        block = try body.file.read(body.slices[next])
        next += 1
        offset = 0
      }
      let bytes = min(len, block.count - offset)
      block.copyBytes(to: buffer, from: offset..<(offset + bytes))
      offset += bytes
      return bytes
    } catch {
      problem = error
      state = .error
      return -1
    }
  }
}
