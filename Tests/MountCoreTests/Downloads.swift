import Foundation
import Testing

@testable import MountCore

@Test func copies() async throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? fm.removeItem(at: root) }
  let dest = root.appendingPathComponent("copy")
  var p = Profile()
  p.name = "Copy"
  p.kind = .demo
  let storage = try Storage(Account(p))
  let control = DownloadControl()
  control.pause()
  let job = Task {
    try await storage.download("Leia-me.txt", to: dest, control: control) { _, _ in }
  }
  try await Task.sleep(for: .milliseconds(30))
  #expect(!fm.fileExists(atPath: dest.path))
  #expect(try await storage.list("").count == 2)
  control.resume()
  try await job.value
  let expected = try await storage.stat("Leia-me.txt")
  #expect(try Data(contentsOf: dest) == storageBytes(expected))
  await #expect(throws: Failure.self) {
    try await storage.download("Leia-me.txt", to: dest, control: control) { _, _ in }
  }
  try fm.removeItem(at: dest)
  await #expect(throws: CancellationError.self) {
    try await storage.download("Exemplos/100 GiB.bin", to: dest, control: control) { _, _ in
      control.cancel()
    }
  }
  #expect(try fm.contentsOfDirectory(atPath: root.path).isEmpty)
}
private func storageBytes(_ entry: Entry) throws -> Data {
  try Demo.read(entry.name, at: 0, count: Int(entry.size))
}
