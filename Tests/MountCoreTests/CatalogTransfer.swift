import Foundation
import Testing

@testable import MountCore

private func transfer(
  _ data: Data, dav: Bool = false, strideSize: Int = 65535, clock: Listing.UnixClock? = nil
) throws
  -> CatalogBody
{
  let base = dav ? URL(string: "https://catalog.invalid/dir/") : nil
  let pipe = try CatalogTransfer(base: base, keepFree: 0, check: {})
  #expect(throws: Failure.self) { try pipe.body() }
  try data.withUnsafeBytes { raw in
    let bytes = raw.bindMemory(to: UInt8.self)
    for start in stride(from: 0, to: data.count, by: strideSize) {
      try pipe.receive(bytes.baseAddress! + start, count: min(strideSize, data.count - start))
    }
  }
  try pipe.complete(count: data.count)
  return try pipe.body(clock: clock)
}

private func read(_ response: CatalogBody, limit: Int = LargeCatalog.limit) throws -> [Entry] {
  var result = [Entry]()
  try response.pages(in: "dir", limit: limit, check: {}) { result.append(contentsOf: $0) }
  return result
}

@Test func pagedFTPDirectoryUsesOneClockAcrossAllSlices() throws {
  var profile = Profile()
  profile.kind = .ftps
  profile.listingTimeZone = "Asia/Tokyo"
  let now = try Date("2026-12-31T15:05:00Z", strategy: .iso8601)
  let clock = try profile.listingClock(now: now)
  let text = (0..<6500).map { n in
    let stamp = n.isMultiple(of: 2) ? "Dec 31 23:59" : "Jan  1 00:04"
    return "-rw-r--r-- 1 user group 6 \(stamp) Entry-\(n)\r\n"
  }.joined()
  let data = Data(text.utf8)
  let response = try transfer(data, strideSize: 997, clock: clock)
  let entries = try read(response)
  #expect(response.slices.count > 1)
  #expect(entries == (try Listing.unix(data, in: "dir", clock: clock)))
  #expect(entries.first?.modified == now.addingTimeInterval(-360))
  #expect(entries.last?.modified == now.addingTimeInterval(-60))
}

@Test func pagedFTPDirectory() throws {
  let list = (0..<11_300).map {
    "-rw-r--r-- 1 user group \($0) Dec 16 2025 Notes ação-\($0).txt\r\n"
  }.joined()
  let data = Data(list.utf8)
  let body = try transfer(data, strideSize: 229)
  #expect(body.slices.count >= 3)
  let entries = try read(body)
  #expect(entries == (try Listing.unix(data, in: "dir")))
  #expect(entries.first?.name == "Notes ação-0.txt")
  #expect(entries.last?.size == 11299)
  #expect(throws: Failure.self) { try read(body, limit: 11299) }
  #expect(throws: Failure.self) { try read(transfer(Data(data.dropLast()))) }
  #expect(throws: Failure.self) {
    try read(transfer(data + Data("-rw-r--r-- 1 user group 0 Dec 16 2025 notes ação-0.txt\n".utf8)))
  }
  #expect(throws: Failure.self) { try read(transfer(data + Data([0xff, 10]))) }
  #expect(throws: Failure.self) {
    try read(transfer(Data(repeating: 42, count: CatalogTransfer.chunk + 7)))
  }
  let current = try CatalogRecheck(body, path: "dir", keepFree: 0, check: {})
  #expect(
    try current.find("Notes ação-11299.txt".decomposedStringWithCanonicalMapping) == entries.last)
  #expect(try current.find("absent") == nil)
  #if DEBUG
    try body.file.damageForTesting(body.slices[1])
    #expect(throws: Failure.self) { try read(body) }
  #endif
}

@Test func pagedDAVDirectory() throws {
  let header = #"<d:multistatus xmlns:d="DAV:">"#
  let footer = "</d:multistatus>"
  let rows = (0..<4107).map { i in
    "<d:response><d:href>/dir/test%20\(i).txt</d:href><d:propstat><d:prop><d:getcontentlength>\(i)</d:getcontentlength><d:getetag>\"v\(i)\"</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
  }
  let data = Data((header + rows.joined() + footer).utf8)
  let result = try transfer(data, dav: true, strideSize: 7777)
  #expect(result.slices.count >= 3)
  let entries = try read(result)
  #expect(entries == (try Listing.dav(data, base: "https://catalog.invalid/dir/", in: "dir")))
  #expect(entries.count == 4107 && entries.last?.name == "test 4106.txt")
  #expect(throws: Failure.self) { try read(result, limit: 4106) }
  for text in [
    header + rows.joined(), header + rows.joined() + rows[0] + footer,
    header + rows[0] + footer + "<more/>",
  ] {
    #expect(throws: Failure.self) { try read(transfer(Data(text.utf8), dav: true)) }
  }
  #if DEBUG
    try result.file.damageForTesting(result.slices[1])
    #expect(throws: Failure.self) { try read(result) }
  #endif
}

@Test func catalogTransferBoundaries() throws {
  for i in 0...10 {
    let prefix = Data(repeating: 32, count: CatalogTransfer.chunk - i)
    #expect(throws: Failure.self) { try transfer(prefix + Data("<!DOCTYPE".utf8), dav: true) }
  }
  #expect(throws: Failure.self) { try transfer(Data([0]), dav: true) }
  let pipe = try CatalogTransfer(base: nil, keepFree: 0, check: {})
  #expect(throws: Failure.self) { try pipe.complete(count: 5) }
  #expect(throws: Failure.self) { try pipe.body() }
  #expect(throws: Failure.self) { try pipe.receive(nil, count: 1) }
  var value: UInt8 = 0
  #expect(throws: Failure.self) { try pipe.receive(&value, count: CatalogTransfer.limit + 1) }
  try pipe.complete(count: 0)
  #expect(throws: Failure.self) { try pipe.complete(count: 0) }
  #expect(throws: Failure.self) { try pipe.receive(&value, count: 1) }
  let stopped = try CatalogTransfer(base: nil, keepFree: 0) { throw CancellationError() }
  #expect(throws: CancellationError.self) { try stopped.receive(nil, count: 0) }
  #expect(throws: CancellationError.self) { try stopped.complete(count: 0) }
}
