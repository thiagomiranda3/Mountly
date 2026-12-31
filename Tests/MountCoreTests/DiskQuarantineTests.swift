import Foundation
import Testing

@testable import MountCore

@Test func recoveryQuarantineRequiresTheDiskDateAndUnchangedFlags() throws {
  typealias Stamp = MacMetadata.DiskStamp
  let start: Int64 = 1_700_000_000
  let end = start + 2
  let attachment = start...end
  func sample(
    _ timestamp: Int64, reported: Int64? = nil, flags: String = "0081", source: String = "",
    event: String = ""
  ) -> Stamp? {
    let date = Date(timeIntervalSince1970: Double(reported ?? timestamp))
    let record = "\(flags);\(String(timestamp, radix: 16));\(source);\(event)"
    return Stamp(Array(record.utf8), systemDate: date)
  }

  let earlier = try #require(sample(start - 10, reported: end))
  let first = try #require(sample(start))
  let renewed = try #require(sample(end))
  #expect(renewed.renewed(from: earlier, during: attachment))
  let prior = try #require(sample(start - 10, reported: start))
  #expect(first.renewed(from: prior, during: attachment))
  #expect(!first.renewed(from: renewed, during: attachment))
  #expect(!first.renewed(from: first, during: attachment))
  for invalid in [
    sample(start - 1), sample(end + 1), sample(end, flags: "0083"), sample(end, flags: "0001"),
  ] {
    let other = try #require(invalid)
    #expect(!other.renewed(from: earlier, during: attachment))
  }
  #expect(sample(end, reported: start) == nil)
  #expect(sample(0) == nil)
  #expect(sample(start, flags: "000") == nil)
  #expect(sample(start, flags: "00000") == nil)
  #expect(
    Stamp(
      Array("0081;6553f100;;".utf8),
      systemDate: Date(timeIntervalSince1970: Double(start) + 0.5)) == nil)
  #expect(!renewed.renewed(from: first, during: attachment))
  let mismatched = try #require(sample(end, reported: end + 1))
  #expect(!mismatched.renewed(from: earlier, during: attachment))
  for outside in [start - 1, end + 1] {
    let a = try #require(sample(start - 10, reported: outside))
    let b = try #require(sample(outside))
    #expect(!b.renewed(from: a, during: attachment))
  }
  #expect(sample(start, flags: "000X") == nil)
  #expect(sample(start, source: "Example") == nil)
  #expect(sample(start, event: UUID().uuidString) == nil)
  #expect(Stamp(Array("0081;6553f100;;".utf8), systemDate: nil) == nil)
  #expect(
    Stamp(Array("0081:6553f100;;".utf8), systemDate: Date(timeIntervalSince1970: Double(start)))
      == nil)
}
