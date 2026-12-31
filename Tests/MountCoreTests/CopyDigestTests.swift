import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import MountCore

private enum DigestChange: CaseIterable, Sendable {
  case none, replace, truncate, append, pause, cancel
}

@Test(.serialized, arguments: DigestChange.allCases)
private func finalCopyDigestPinsTheFileAndHonorsControl(_ change: DigestChange) throws {
  let sample = try PartialCopyFixture()
  defer { sample.finish() }
  let item = sample.root.appending(path: "stage")
  let original = sample.root.appending(path: "original")
  let incoming = Data(repeating: 0xA4, count: (2 << 20) + 97)
  let stage = try CopyStage(exclusive: item)
  try stage.append(incoming)
  try stage.file.synchronize()
  let cursor: UInt64 = 43
  try stage.file.seek(toOffset: cursor)
  let control = DownloadControl()
  let phases = Mutex([CopyPhase]())
  control.observePhases { [weak control] phase in
    phases.withLock { $0.append(phase) }
    guard case .checkingLocal(1 << 20, _) = phase else { return }
    do {
      switch change {
      case .none: break
      case .replace:
        try FileManager.default.moveItem(at: item, to: original)
        try incoming.write(to: item, options: .withoutOverwriting)
      case .truncate, .append:
        let other = try FileHandle(forWritingTo: item)
        defer { try? other.close() }
        if change == .truncate {
          try other.truncate(atOffset: 123)
        } else {
          try other.seekToEnd()
          try other.write(contentsOf: Data([88]))
        }
      case .pause:
        control?.pause()
        control?.resume()
      case .cancel: control?.cancel()
      }
    } catch { Issue.record(error) }
  }
  func inspect() throws -> Data {
    try stage.digest(using: CopyVerification(control: control, sequence: 0))
  }
  switch change {
  case .none: #expect(try inspect() == Data(SHA256.hash(data: incoming)))
  case .pause: #expect(throws: DownloadPaused.self) { try inspect() }
  case .cancel: #expect(throws: CancellationError.self) { try inspect() }
  default: #expect(throws: Failure.self) { try inspect() }
  }
  let events = phases.withLock { $0 }
  #expect(events.first == .checkingLocal(checked: 0, saved: Int64(incoming.count)))
  #expect(events.last == .transferring)
  #expect(try stage.file.offset() == cursor)
  #expect(!FileManager.default.fileExists(atPath: sample.destination.path))
  if change == .replace {
    stage.removeIfUnchanged()
    #expect(try Data(contentsOf: item) == incoming)
    #expect(try Data(contentsOf: original) == incoming)
  }
}
