import Foundation

/// Preconditions on the Finder-facing WebDAV resource (RFC 9110, section 13).
/// A weak validator may avoid a transfer, never authorize a splice or replacement.
package struct HTTPConditions: Sendable {
  private enum Tags: Sendable {
    case any
    case list([Tag])

    private static var invalid: Failure { Failure(L("Requisição inválida."), 400) }

    struct Tag: Sendable {
      let quoted: ArraySlice<UInt8>
      let weak: Bool
    }

    init(_ value: String) throws {
      if value == "*" {
        self = .any
        return
      }
      // Quoted opaque tags can contain commas and backslashes. A backslash
      // is data, not an escape character. Keep the original UTF-8 bytes.
      var input = Array(value.utf8)[...]
      var tags = [Tag]()
      var empty = 0
      while !input.isEmpty {
        while input.first == 32 || input.first == 9 { input.removeFirst() }
        if input.isEmpty { break }
        if input.first == 44 {
          empty += 1
          guard empty <= 8 else { throw Self.invalid }
          input.removeFirst()
          continue
        }
        let weak = input.starts(with: [87, 47])
        if weak { input.removeFirst(2) }
        guard input.first == 34, let end = input.dropFirst().firstIndex(of: 34),
          input[..<end].allSatisfy({ $0 >= 33 && $0 != 127 })
        else { throw Self.invalid }
        tags.append(Tag(quoted: input[...end], weak: weak))
        input = input[(end + 1)...]
        while input.first == 32 || input.first == 9 { input.removeFirst() }
        guard input.isEmpty || input.removeFirst() == 44 else { throw Self.invalid }
      }
      guard !tags.isEmpty else { throw Self.invalid }
      self = .list(tags)
    }

    func matches(_ current: Entry?, strong: Bool) -> Bool {
      guard let current else { return false }
      guard case .list(let tags) = self else { return true }
      let value = current.etag.utf8
      let weak = value.starts(with: [87, 47])
      guard !strong || !weak else { return false }
      let quoted = value.dropFirst(weak ? 2 : 0)
      return tags.contains {
        (!strong || !$0.weak) && $0.quoted.elementsEqual(quoted)
      }
    }
  }

  // A native cleanup of a just-created file has no wire precondition.
  // Retain the original expectation even after the Mac releases its lock.
  var finderFile: FinderLocks.File?
  var finderMove: FinderLocks.Move?
  var finderSaveFolder: FinderSaveFolder?
  var packageMember: FinderPackageSave?
  var packagePublication: FinderPackageSave.Publication?
  private let match: Tags?
  private let excluded: Tags?
  private let unmodifiedSince: Date?
  private let modifiedSince: Date?
  private let rangeValidator: String?

  init(_ headers: [String: String]) throws {
    match = try headers["if-match"].map(Tags.init)
    excluded = try headers["if-none-match"].map(Tags.init)
    unmodifiedSince = match == nil ? headers["if-unmodified-since"].flatMap(Self.date) : nil
    modifiedSince = excluded == nil ? headers["if-modified-since"].flatMap(Self.date) : nil
    rangeValidator = headers["range"] == nil ? nil : headers["if-range"]
  }

  var needsCurrentEntry: Bool {
    finderFile != nil || match != nil || excluded != nil || unmodifiedSince != nil
      || modifiedSince != nil
      || rangeValidator != nil
  }

  /// Protected deletion requires one precise version. Lists and existence
  /// checks still need a recent, independent FinderVersions witness.
  var singleStrongMatch: String? {
    guard case .list(let tags) = match, tags.count == 1, let tag = tags.first, !tag.weak
    else { return nil }
    return String(decoding: tag.quoted, as: UTF8.self)
  }

  private static func date(_ value: String) -> Date? {
    guard (20...40).contains(value.utf8.count) else { return nil }
    let format = httpDateFormatter()
    if let date = format.date(from: value) { return date }
    format.dateFormat = "EEEE, dd-MMM-yy HH:mm:ss 'GMT'"
    if let date = format.date(from: value) { return date }
    format.dateFormat = "EEE MMM d HH:mm:ss yyyy"
    return format.date(from: value)
  }

  private func checkMatch(_ current: Entry?) throws {
    if let match, !match.matches(current, strong: true) {
      throw Failure(L("Destino modificado."), 412)
    }
    if let unmodifiedSince, let current,
      current.modified.timeIntervalSince1970.rounded(.down) > unmodifiedSince.timeIntervalSince1970
    {
      throw Failure(L("Destino modificado."), 412)
    }
  }

  func require(_ current: Entry?) throws {
    if let finderFile, current != finderFile.entry { throw Failure(L("Destino modificado."), 412) }
    try checkMatch(current)
    if excluded?.matches(current, strong: false) == true {
      throw Failure(L("Destino modificado."), 412)
    }
  }

  /// Only GET and HEAD can yield 304. Test If-Match first even if the
  /// representation would also match If-None-Match.
  func notModified(_ current: Entry, allowDate: Bool = true) throws -> Bool {
    try checkMatch(current)
    if let excluded { return excluded.matches(current, strong: false) }
    if allowDate, let modifiedSince, current.modified.timeIntervalSince1970 > 0 {
      return current.modified.timeIntervalSince1970.rounded(.down)
        <= modifiedSince.timeIntervalSince1970
    }
    return false
  }

  func permitsRange(_ entry: Entry) -> Bool {
    guard let rangeValidator else { return true }
    // None of the remote timestamps guarantee at most one revision per second.
    return entry.versioned && entry.etag.utf8.elementsEqual(rangeValidator.utf8)
  }
}
