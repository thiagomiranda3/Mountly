import Foundation

/// Map checked Darwin records to the items shown in the pending files window.
enum PendingAttributes {
  static var required: attrgroup_t { DirectoryBatch.created.required }

  private static func item(_ row: DirectoryBatch.Row) -> PendingWindow.Item? {
    if row.name == ".DS_Store" && row.type == VREG.rawValue { return nil }
    let date = Date(timeIntervalSince1970: Double(row.time.tv_sec) + Double(row.time.tv_nsec) / 1e9)
    return .init(name: row.name, created: date, directory: row.type == VDIR.rawValue)
  }

  static func read(
    _ fd: Int32, consume: (PendingWindow.Item) throws -> Void
  ) throws -> Bool {
    try DirectoryBatch.created.read(fd) { if let value = item($0) { try consume(value) } }
  }

  static func parse(
    _ buffer: UnsafeRawBufferPointer, count: Int, consume: (PendingWindow.Item) throws -> Void
  ) throws {
    try DirectoryBatch.created.parse(buffer, count: count) {
      if let value = item($0) { try consume(value) }
    }
  }
}
