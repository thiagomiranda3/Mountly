#if DEBUG
  import Foundation
  import Testing

  @testable import MountCore

  // A separate marker in every provider block distinguishes displaced
  // parts, and different markers distinguish two simultaneous sessions.
  func markDropboxBlocks(_ file: FileHandle, mib: Int64, second: Bool = false) throws {
    try file.truncate(atOffset: UInt64(mib) << 20)
    for block in stride(from: Int64(0), to: mib, by: 4) {
      try file.seek(toOffset: UInt64(block) << 20)
      try file.write(contentsOf: Data([UInt8(block / 4) ^ (second ? 128 : 0)]))
    }
  }

  extension DropboxCopyLab {
    func checkUploadSessions(path: URL) async throws {
      for mode in ["partbadid", "partbadack", "partcut", "partlostack", "partoffset", "partdigest"]
      {
        await #expect(throws: Failure.self) { try await send(mode) }
      }
      for mode in ["partpreempt", "partrace"] {
        do {
          _ = try await send(mode)
          Issue.record("A competing publication was accepted")
        } catch let failure as Failure {
          try #require(failure.status == 409)
        }
      }
      let blocked = path.appendingPathExtension("blocked")
      try Data([67]).write(to: blocked, options: .withoutOverwriting)
      defer { try? FileManager.default.removeItem(at: blocked) }
      let permit = try await authorize("partdisk")
      await #expect(throws: (any Error).self) {
        try await permit.send(
          source, as: "Relatório partdisk 😀.bin", for: account, recordingAt: blocked
        ) { _ in }
      }
      try #require(try Data(contentsOf: blocked) == Data([67]))
      try #require(try await CloudCopyRecord.count(for: account.profile.id, base: records) == 0)
      try await cancelUnresponsiveRequests(["parthold", "partfinishhold"])
      try #require(try await send("partlost") == .matchingWithoutReceipt)
      for mode in ["partabsent", "partcorrupt", "partcutread", "partwrongrev"] {
        try #require(try await send(mode) == .uncertain)
      }
      try #require(try await CloudCopyRecord.count(for: account.profile.id, base: records) == 5)
      try source.confirmSelection()
      let mutation = try await authorize("partchanged")
      let replacement = Data("Edited while uploading".utf8)
      await #expect(throws: Failure.self) {
        try await mutation.send(
          source, as: "Relatório partchanged 😀.bin", for: account, recordingAt: records
        ) { phase in
          if phase == .awaitingReceipt { try? replacement.write(to: path, options: .atomic) }
        }
      }
      try #require(try Data(contentsOf: path) == replacement)
      try #require(try await CloudCopyRecord.count(for: account.profile.id, base: records) == 5)
      print(
        "PASS Dropbox sessions refused stale, conflicting and incomplete transfers, five pending checks"
      )
    }
  }
#endif
