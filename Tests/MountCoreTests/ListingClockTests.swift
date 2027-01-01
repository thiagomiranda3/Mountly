import Foundation
import Testing

@testable import MountCore

private func unixTimes(_ fields: [String], now: String, zone: TimeZone) throws -> [Date] {
  let instant = try Date(now, strategy: .iso8601)
  let clock = Listing.UnixClock(now: instant, timeZone: zone)
  let rows = fields.enumerated().map {
    "-rw-r--r--  1 me users  42 \($0.element)   Café \($0.offset)\r\n"
  }
  let entries = try Listing.unix(Data(rows.joined().utf8), clock: clock)
  #expect(entries.map(\.name) == fields.indices.map { "  Café \($0)" })
  return entries.map(\.modified)
}

@Test func unixListingAssignsTheYearAtBothSidesOfMidnight() throws {
  let times = try unixTimes(
    ["Dec 31 23:55", "Jan  1 00:05", "DEC 31  2022", "Jul  7 08:08", "Jan  1 00:05"],
    now: "2027-01-01T03:15:00Z", zone: #require(TimeZone(identifier: "America/Sao_Paulo")))
  let expected = try [
    "2027-01-01T02:55:00Z", "2027-01-01T03:05:00Z", "2022-12-31T03:00:00Z",
    "2026-07-07T11:08:00Z", "2027-01-01T03:05:00Z",
  ].map { try Date($0, strategy: .iso8601) }
  #expect(times == expected)
  let forward = try unixTimes(
    ["Dec 31 23:53", "Jan  1 03:30", "Jan  3 04:15"],
    now: "2026-12-31T23:58:00Z", zone: .gmt)
  #expect(
    forward
      == (try [
        "2026-12-31T23:53:00Z", "2027-01-01T03:30:00Z", "2026-01-03T04:15:00Z",
      ].map { try Date($0, strategy: .iso8601) }))
}

@Test func unixListingValidatesCalendarDaysWithoutRollingToAnotherMonth() throws {
  let times = try unixTimes(
    [
      "Feb 29  2024", "Feb 29 09:45", "Feb 29  2023", "Feb 31 00:00", "Feb 28 24:00",
      "Feb 28 12:60", "Jul 00 16:20", "Mar 16 02:+8", "Unknown 10 12:40",
    ],
    now: "2024-03-01T07:30:00Z", zone: .gmt)
  #expect(times.first == (try Date("2024-02-29T00:00:00Z", strategy: .iso8601)))
  #expect(times[1] == (try Date("2024-02-29T09:45:00Z", strategy: .iso8601)))
  #expect(times.dropFirst(2).allSatisfy { $0 == .distantPast })
  let missing = try unixTimes(
    ["Mar 10 02:30", "Mar 10 03:30"], now: "2024-03-11T12:00:00Z",
    zone: #require(TimeZone(identifier: "America/New_York")))
  #expect(missing[0] == .distantPast)
  #expect(missing[1] == (try Date("2024-03-10T07:30:00Z", strategy: .iso8601)))
}

@Test func unixListingZonesSurviveConnectionTemplatesAndSettingsArchives() throws {
  let when = try Date("2027-01-01T03:15:00Z", strategy: .iso8601)
  for kind in [Provider.sftp, .ftp, .ftps, .implicitFTPS] {
    var p = Profile()
    p.kind = kind
    p.name = "Photos"
    p.host = "files.example"
    p.user = "fixture"
    let original = try JSONEncoder().encode(p)
    #expect(!String(decoding: original, as: UTF8.self).contains("listingTimeZone"))
    let legacy = try JSONDecoder().decode(Profile.self, from: original)
    #expect(try legacy.kind.checkedListingZone(legacy.listingTimeZone) == nil)
    #expect(
      try ConnectionTemplate.read(ConnectionTemplate(legacy).encoded()).profile.listingTimeZone
        == nil)
    for (zone, expected) in [
      ("UTC", "2026-12-31T23:55:00Z"),
      ("America/Sao_Paulo", "2027-01-01T02:55:00Z"),
      ("Asia/Tokyo", "2026-12-31T14:55:00Z"),
    ] {
      p.listingTimeZone = zone
      let record = SettingsArchive.Connection(p, favorites: [], includeNetworks: false)
      let backup = try SettingsArchive(connections: [record], performance: SettingsArchive.defaults)
      let archive = try SettingsArchive.read(backup.encoded())
      let restored = try #require(archive.connections.first).draft().profile
      #expect(restored.listingTimeZone == zone && restored.readOnly && restored.user.isEmpty)
      let row = "-rw-r--r-- 1 user group 42 Dec 31 23:55 Café\r\n"
      let files = try Listing.unix(Data(row.utf8), clock: restored.listingClock(now: when))
      let instant = try Date(expected, strategy: .iso8601)
      #expect(files == [Entry(name: "Café", size: 42, modified: instant)])
      #expect(try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(p)) == p)
    }
  }
}

@Test func unixListingZoneRejectsUnrecognizedAndUnrelatedSettings() throws {
  var p = Profile()
  p.host = "files.example"
  p.name = "Files"
  for bad in [
    "", "Not/A_Zone", "UTC\u{0000}ignored", "/etc/localtime", String(repeating: "a", count: 500),
  ] {
    p.listingTimeZone = bad
    #expect(throws: Failure.self) { try p.validate() }
    #expect(throws: Failure.self) { try ConnectionTemplate(p).encoded() }
    let forged = try JSONEncoder().encode(ConnectionTemplate(p))
    #expect(throws: Failure.self) { try ConnectionTemplate.read(forged) }
  }
  p.listingTimeZone = "UTC"
  p.kind = .dav
  #expect(throws: Failure.self) { try p.validate() }
  var document = try #require(
    JSONSerialization.jsonObject(with: ConnectionTemplate(p).encoded()) as? [String: Any])
  #expect(document["listingTimeZone"] == nil)
  document["listingTimeZone"] = "UTC"
  #expect(throws: Failure.self) {
    try ConnectionTemplate.read(JSONSerialization.data(withJSONObject: document))
  }
}

@Test func unixListingUsesSeasonalOffsetsAndNeverTreatsLinksAsFiles() throws {
  var p = Profile()
  p.kind = .implicitFTPS
  p.listingTimeZone = "America/New_York"
  let now = try Date("2026-08-11T15:20:00Z", strategy: .iso8601)
  let clock = try p.listingClock(now: now)
  let text =
    [
      "-rw-r--r-- 1 owner group 5 Mar  1 08:00 Cold",
      "lrwxrwxrwx 1 owner group 4 Jul 31 09:00 Alias -> Cold",
      "-rw-r--r-- 1 owner group 5 Aug  9 08:00 Warm",
    ].joined(separator: "\r\n") + "\r\n"
  let entries = try Listing.unix(Data(text.utf8), remaining: 2, clock: clock)
  #expect(entries.map(\.name) == ["Cold", "Warm"])
  #expect(
    entries.map(\.modified)
      == (try [
        "2026-03-01T13:00:00Z", "2026-08-09T12:00:00Z",
      ].map { try Date($0, strategy: .iso8601) }))
}
