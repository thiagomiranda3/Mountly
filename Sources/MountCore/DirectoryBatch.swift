import Foundation

/// Bulk directory attributes use a packed Darwin format. FSOPT_PACK_INVAL_ATTRS
/// keeps the offsets fixed. Only the fields marked as present are usable.
enum DirectoryBatch {
  case created

  struct Row {
    let name: String
    let type: fsobj_type_t
    let time: timespec
  }

  private var failure: Failure { Journal.unavailable }
  private enum AttributesError: Error { case unsupportedDate }
  var required: attrgroup_t {
    attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
      | attrgroup_t(ATTR_CMN_NAME | ATTR_CMN_ERROR | ATTR_CMN_OBJTYPE | ATTR_CMN_CRTIME)
  }
  private static let flags = MemoryLayout<UInt32>.size
  private static let error = flags + MemoryLayout<attribute_set_t>.size
  private static let reference = error + MemoryLayout<UInt32>.size
  private static let kind = reference + MemoryLayout<attrreference_t>.size
  private static let timestamp = kind + MemoryLayout<fsobj_type_t>.size
  private static let header = timestamp + MemoryLayout<timespec>.size

  /// Return false if the filesystem cannot supply these attributes. The
  /// caller must discard any partial selection and open a new stream.
  /// A failed or incomplete read never supplies the list shown to the user.
  func read(
    _ fd: Int32, consume: (Row) throws -> Void
  ) throws -> Bool {
    var request = attrlist()
    request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
    request.commonattr = required
    var buffer = [UInt64](repeating: 0, count: 8192)
    return try buffer.withUnsafeMutableBytes { raw in
      var first = true
      while true {
        try Task.checkCancellation()
        let count = getattrlistbulk(
          fd, &request, raw.baseAddress, raw.count, UInt64(FSOPT_PACK_INVAL_ATTRS))
        if count == 0 { return true }
        if count < 0 {
          if errno == EINTR { continue }
          if first && (errno == ENOTSUP || errno == EINVAL || errno == ENOSYS) { return false }
          throw failure
        }
        first = false
        do {
          try parse(UnsafeRawBufferPointer(raw), count: Int(count), consume: consume)
        } catch AttributesError.unsupportedDate {
          return false
        }
      }
    }
  }

  func parse(
    _ buffer: UnsafeRawBufferPointer, count: Int, consume: (Row) throws -> Void
  ) throws {
    let header = Self.header
    var start = 0
    guard count >= 0, count <= buffer.count / header else { throw failure }
    for index in 0..<count {
      if index.isMultiple(of: 128) { try Task.checkCancellation() }
      guard start <= buffer.count - header else { throw failure }
      let length = Int(buffer.loadUnaligned(fromByteOffset: start, as: UInt32.self))
      guard length >= header, length <= buffer.count - start, length.isMultiple(of: 8) else {
        throw failure
      }
      let present = buffer.loadUnaligned(
        fromByteOffset: start + Self.flags, as: attribute_set_t.self)
      let fields = required & ~attrgroup_t(ATTR_CMN_CRTIME)
      guard present.commonattr & fields == fields,
        buffer.loadUnaligned(fromByteOffset: start + Self.error, as: UInt32.self) == 0
      else { throw failure }
      guard present.commonattr & required == required else { throw AttributesError.unsupportedDate }

      let ref = buffer.loadUnaligned(
        fromByteOffset: start + Self.reference, as: attrreference_t.self)
      let offset = Self.reference + Int(ref.attr_dataoffset)
      let size = Int(ref.attr_length)
      guard offset >= header, size > 1, offset <= length - size else { throw failure }
      let begin = start + offset
      let end = begin + size - 1
      guard buffer[end] == 0, let base = buffer.baseAddress else { throw failure }
      let pointer = base.advanced(by: begin)
      guard memchr(pointer, 0, size - 1) == nil, memchr(pointer, 47, size - 1) == nil,
        let name = String(
          validating: UnsafeRawBufferPointer(rebasing: buffer[begin..<end]), as: UTF8.self),
        name != ".", name != ".."
      else { throw failure }

      let type = buffer.loadUnaligned(fromByteOffset: start + Self.kind, as: fsobj_type_t.self)
      let time = buffer.loadUnaligned(fromByteOffset: start + Self.timestamp, as: timespec.self)
      guard (0..<1_000_000_000).contains(time.tv_nsec) else { throw failure }
      try consume(Row(name: name, type: type, time: time))
      start += length
    }
  }
}
