import CoreServices
import Foundation

extension MacMetadata {
  /// Only the recovery copy of a file from our live edit disk can
  /// acquire the disk's own anonymous quarantine date. Never remove, set
  /// or rewrite an attribute. Store the full destination signature.
  struct DiskStamp: Equatable {
    private let bytes: [UInt8]
    private let seconds: UInt32
    private let effective: UInt32

    init?(_ bytes: [UInt8], systemDate: Date?) {
      // On a mounted disk the effective date reported by macOS can
      // be newer than the raw record. The copy must encode that exact
      // effective date. Never infer the date from the wall clock alone.
      guard let systemDate, bytes.count == 15, bytes[4] == 59, bytes[13] == 59, bytes[14] == 59,
        bytes[0..<4].allSatisfy(Self.hex), bytes[5..<13].allSatisfy(Self.hex),
        let value = UInt32(String(decoding: bytes[5..<13], as: UTF8.self), radix: 16),
        value > 0, let reported = UInt32(exactly: systemDate.timeIntervalSince1970),
        reported >= value
      else { return nil }
      self.bytes = bytes
      self.seconds = value
      self.effective = reported
    }

    private static func hex(_ b: UInt8) -> Bool {
      (48...57).contains(b) || (97...102).contains(b) || (65...70).contains(b)
    }

    func renewed(from source: DiskStamp, during interval: ClosedRange<Int64>) -> Bool {
      bytes.prefix(4).elementsEqual(source.bytes.prefix(4))
        && source.effective == seconds && effective == seconds
        && seconds > source.seconds && interval.contains(Int64(seconds))
    }

    static func read(_ url: URL) -> Self? {
      var raw = [UInt8](repeating: 0, count: 15)
      guard getxattr(url.path, "com.apple.quarantine", &raw, 15, 0, XATTR_NOFOLLOW) == 15
      else { return nil }
      let clean = URL(fileURLWithPath: url.path)
      let values = try? clean.resourceValues(forKeys: [.quarantinePropertiesKey])
      let stamp = values?.quarantineProperties?[kLSQuarantineTimeStampKey as String] as? Date
      return Self(raw, systemDate: stamp)
    }
  }
}

extension EditSession {
  /// Separate a new date applied on copy from a changed edit. This
  /// exception is limited to an active disk and a private recovery
  /// copy or archive snapshot. Exports never change or clear quarantine.
  func verifyRetainedMetadata(from source: URL, to dest: URL) throws {
    var info = stat()
    guard let device, lstat(source.path, &info) == 0, info.st_dev == device,
      info.st_mode & S_IFMT == S_IFREG,
      let a = MacMetadata.DiskStamp.read(source),
      let b = MacMetadata.DiskStamp.read(dest),
      let attachmentTime, b.renewed(from: a, during: attachmentTime)
    else {
      try MacMetadata.verifyCopy(from: source, to: dest)
      return
    }
    guard
      try MacMetadata.signature(source, allowingAddedQuarantine: true)
        == MacMetadata.signature(dest, allowingAddedQuarantine: true),
      MacMetadata.DiskStamp.read(source) == a, MacMetadata.DiskStamp.read(dest) == b
    else { throw changed }
  }
}
