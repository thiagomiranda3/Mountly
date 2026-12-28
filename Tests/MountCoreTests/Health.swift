import Foundation
import Testing

@testable import MountCore

@Test func healthDoesNotConnect() async throws {
  var profile = Profile()
  profile.kind = .s3
  profile.name = "private-name"
  profile.bucket = "private-bucket"
  profile.host = "private-host.example"
  profile.user = "private-user"
  profile.root = "private-folder"
  let storage = try Storage(Account(profile, secret: "private-secret"))
  let first = storage.transportHealth
  #expect(first.lastSuccess == nil && first.requests == 0)
  #expect(storage.activeReservations == 0)
  let reservation = try MutationGuard.shared.reserve(profile, ["private-file"])
  defer { MutationGuard.shared.release(reservation) }
  #expect(storage.activeReservations == 1)
  let report = storage.transportHealth.report(
    profile.kind, reservations: storage.activeReservations, pending: 2, freeBytes: nil)
  #expect(!report.contains("private"))
  #expect(report.contains("local_reservations=1"))
  #expect(report.contains("pending=2"))
  #expect(storage.transportHealth == first)
  let status = await storage.statistics()
  #expect(status.requests == 0 && !status.connected)
}

@Test func volumeHealthBounds() async throws {
  let monitor = TransportHealth()
  await withTaskGroup(of: Void.self) { group in
    for _ in 0..<20 {
      group.addTask {
        for _ in 0..<100 {
          monitor.record(.list, .success, firstByte: 1200, received: 128, sent: 10)
        }
      }
    }
  }
  let before = monitor.snapshot
  #expect(before.operations == ["LIST": 2000])
  #expect(before.downloaded == 256000 && before.uploaded == 20000)
  #expect(before.firstByteUS == 1200)
  monitor.record(.get, .failure, received: 128)
  monitor.record(.get, .cancelled, received: 16)
  let interrupted = monitor.snapshot
  #expect(interrupted.failures == 1 && interrupted.consecutiveFailures == 1)
  #expect(interrupted.lastFailure != nil && interrupted.lastSuccess == before.lastSuccess)
  #expect(interrupted.downloaded == 256144)
  monitor.record(.put, .success, sent: 12)
  let recovered = monitor.snapshot
  #expect(recovered.consecutiveFailures == 0 && recovered.failures == 1)
  #expect(recovered.requests == 2003)
  #expect(recovered.operations.count == 3)
}
