import Foundation
import Testing

@testable import MountCore

@Test func pendingAdmissionRejectsUncertaintyAndHandlesFinderFiles() async throws {
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let id = UUID()
  defer { try? fm.removeItem(at: root) }
  #expect(try await !Journal.inspectPending(id, base: root))
  try Journal.prepareDirectory(for: id, base: root)
  let directory = root.appendingPathComponent(id.uuidString)
  let metadata = directory.appendingPathComponent(".DS_Store")
  let file = directory.appendingPathComponent(".draft")
  try Data("Finder".utf8).write(to: metadata)
  #expect(try !Journal.hasPending(id, base: root))
  try Data("local".utf8).write(to: file)
  #expect(try await Journal.inspectPending(id, base: root))
  try fm.removeItem(at: file)
  try fm.removeItem(at: metadata)
  try fm.createDirectory(at: metadata, withIntermediateDirectories: false)
  #expect(try Journal.hasPending(id, base: root))
  try fm.removeItem(at: metadata)
  try fm.createSymbolicLink(at: metadata, withDestinationURL: file)
  #expect(try Journal.hasPending(id, base: root))
  try fm.removeItem(at: metadata)
  let preserved = root.appendingPathComponent("saved")
  try fm.moveItem(at: directory, to: preserved)
  try fm.createSymbolicLink(at: directory, withDestinationURL: preserved)
  await #expect(throws: Failure.self) { try await Journal.inspectPending(id, base: root) }
  try fm.removeItem(at: directory)
  try fm.moveItem(at: preserved, to: directory)
  #expect(try await !Journal.inspectPending(id, base: root))
  let task = Task {
    withUnsafeCurrentTask { $0?.cancel() }
    return try await Journal.inspectPending(id, base: root)
  }
  await #expect(throws: CancellationError.self) { try await task.value }
}

@Test func pendingAdmissionStopsOnFirstAndChecksAbsenceTwice() throws {
  let fm = FileManager.default
  let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try fm.createDirectory(at: directory, withIntermediateDirectories: false)
  defer { try? fm.removeItem(at: directory) }
  for i in 0..<32 { try Data().write(to: directory.appendingPathComponent(String(i))) }
  var info = stat()
  try #require(lstat(directory.path, &info) == 0)
  var visits = 0
  let found = try CheckedDirectory.contains(directory, initial: info) { _ in
    visits += 1
    return true
  }
  #expect(found && visits == 1)
  visits = 0
  let empty = try CheckedDirectory.contains(directory, initial: info) { _ in
    visits += 1
    return false
  }
  #expect(!empty && visits == 64)
  visits = 0
  #expect(throws: Failure.self) {
    try CheckedDirectory.contains(directory, initial: info) { _ in
      visits += 1
      if visits == 33 {
        let path = directory.appendingPathComponent("new")
        #expect(mkdir(path.path, 0o700) == 0)
      }
      return false
    }
  }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_ADMISSION_COST"] != nil))
func pendingAdmissionCost() throws {
  let n = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_ADMISSION_COST"].flatMap(Int.init))
  try #require((1...10_000).contains(n))
  let fm = FileManager.default
  let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? fm.removeItem(at: root) }
  let id = UUID()
  try Journal.prepareDirectory(for: id, base: root)
  let directory = root.appendingPathComponent(id.uuidString)
  for _ in 0..<n {
    guard mkdir(directory.appendingPathComponent(UUID().uuidString).path, 0o700) == 0 else {
      throw Failure("Could not prepare directory")
    }
  }
  var elapsed = [Bool: [Double]]()
  for i in 0..<6 {
    for full in [i.isMultiple(of: 2), !i.isMultiple(of: 2)] {
      let started = DispatchTime.now()
      for _ in 0..<32 {
        let found =
          try full ? !Journal.pending(id, base: root).isEmpty : Journal.hasPending(id, base: root)
        try #require(found)
      }
      let ms = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e6
      elapsed[full, default: []].append(ms)
    }
  }
  func median(_ all: [Double]) -> Double {
    let samples = all.sorted()
    return (samples[2] + samples[3]) / 2
  }
  let all = median(try #require(elapsed[true]))
  let first = median(try #require(elapsed[false]))
  print("PENDING_CHECK folders=\(n) iterations=32 enumeration_ms=\(all) first_ms=\(first)")
}
