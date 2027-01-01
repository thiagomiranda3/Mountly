// Standalone positive/negative control. Compile without MountCore.
import Foundation
import Synchronization

@main struct NativeRead {
  struct Listing: Error { let reason: String }
  static func demand(_ flag: Bool, _ description: String) throws {
    if !flag { throw Listing(reason: description) }
  }
  static func verify(_ names: [String], expected: [String]) throws {
    try demand(names.count == expected.count, "count \(names.count)")
    if names != expected {
      let table = Set(names)
      try demand(
        table.count == expected.count && expected.allSatisfy { table.contains($0) },
        "unexpected entries at \(table.count)")
    }
  }
  static func read(_ path: String, via api: Int, limit: Int) throws -> [String] {
    if api == 0 { return try FileManager.default.contentsOfDirectory(atPath: path) }
    var names = [String]()
    if api == 1 {
      guard let dir = opendir(path) else { throw Listing(reason: "open") }
      defer { closedir(dir) }
      while true {
        errno = 0
        guard let row = readdir(dir) else {
          try demand(errno == 0, "errno \(errno)")
          break
        }
        try demand(names.count < limit + 2, "too many rows")
        let name = withUnsafeBytes(of: &row.pointee.d_name) {
          String(decoding: $0.prefix(Int(row.pointee.d_namlen)), as: UTF8.self)
        }
        if name != "." && name != ".." { names.append(name) }
      }
      return names
    }
    let fd = open(path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    try demand(fd >= 0, "open")
    defer { close(fd) }
    var request = attrlist()
    request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
    request.commonattr =
      attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
      | attrgroup_t(
        ATTR_CMN_ERROR | ATTR_CMN_NAME | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME)
    request.fileattr = attrgroup_t(ATTR_FILE_DATALENGTH)
    var buffer = [UInt64](repeating: 0, count: 8192)
    try buffer.withUnsafeMutableBytes { raw in
      while true {
        let n = getattrlistbulk(
          fd, &request, raw.baseAddress, raw.count, UInt64(FSOPT_PACK_INVAL_ATTRS))
        if n == 0 { break }
        try demand(n > 0, "getattrlistbulk errno \(errno) row \(names.count)")
        var at = 0
        for _ in 0..<n {
          try demand(at <= raw.count - 36, "row")
          let len = Int(raw.loadUnaligned(fromByteOffset: at, as: UInt32.self))
          try demand(len >= 36 && len <= raw.count - at, "bad length")
          let err = raw.loadUnaligned(fromByteOffset: at + 24, as: UInt32.self)
          try demand(err == 0, "bulk row error \(err)")
          let ref = raw.loadUnaligned(fromByteOffset: at + 28, as: attrreference_t.self)
          let start = at + 28 + Int(ref.attr_dataoffset)
          let end = start + Int(ref.attr_length)
          try demand(
            start >= at + 36 && start < end && end <= at + len && raw[end - 1] == 0, "bad name")
          try demand(names.count < limit, "too many entries")
          names.append(String(decoding: raw[start..<(end - 1)], as: UTF8.self))
          at += len
        }
      }
    }
    return names
  }
  static func main() async throws {
    let args = CommandLine.arguments
    guard args.count == 4, let count = Int(args[2]), (1024...100000).contains(count),
      let rounds = Int(args[3]), (1...100).contains(rounds)
    else { throw Listing(reason: "expected directory, count, rounds") }
    let path = args[1]
    let names = (0..<count).map { String(format: "file-%06d.txt", $0) }
    let failures = Mutex(0)
    for round in 0..<rounds {
      await withTaskGroup(of: Void.self) { group in
        for reader in 0..<6 {
          group.addTask {
            do {
              try verify(read(path, via: reader % 3, limit: count), expected: names)
            } catch {
              print(
                "NATIVE_FAILED", ["Foundation", "readdir", "bulk"][reader % 3], round, reader, error
              )
              failures.withLock { $0 += 1 }
            }
          }
        }
      }
    }
    print("SUMMARY", count, "reads", rounds * 6, "errors", failures.withLock { $0 })
    if failures.withLock({ $0 }) > 0 { exit(1) }
  }
}
