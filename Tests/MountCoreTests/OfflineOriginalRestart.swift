import CryptoKit
import Foundation
import Testing

@testable import MountCore

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_ORIGINAL_RESTART"] != nil))
func originalRestartWorker() async throws {
  let environment = ProcessInfo.processInfo.environment
  let root = URL(
    filePath: try #require(environment["MOUNTLY_ORIGINAL_RESTART"]), directoryHint: .isDirectory)
  let phase = try #require(environment["MOUNTLY_ORIGINAL_STEP"])
  var profile = Profile()
  profile.name = "Local recovery"
  profile.kind = .dav
  profile.host = "127.0.0.1"
  profile.port = 1
  let storage = try Storage(Account(profile))
  let archive = root.appending(path: "archive")
  let output = root.appending(path: "output")
  let destination = output.appending(path: "Result")
  let files = ["A": Entry(name: "A", size: 8), "B": Entry(name: "B", size: (24 << 20) + 37)]
  if phase == "exit" {
    try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: false)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
    for (name, entry) in files {
      let file = root.appending(path: name)
      let bytes = try Data(contentsOf: file)
      try #require(bytes.count == entry.size)
      try OriginalIntegrity.install(
        file, as: EditSession.savedFile(archive, name),
        size: entry.size, expected: Data(SHA256.hash(data: bytes)))
    }
  }
  let inventory = OfflineInventory(
    originals: files, directories: nil, revisions: [:], archive: archive)
  let job = try OfflineOriginalExport(
    inventory: inventory, source: "restart", selection: nil,
    approved: inventory.estimate(selection: nil))
  let folder = try await LocalCopyFolder.inspect(output)
  let approval = CopyApproval(
    destination, in: folder, from: storage, generation: storage.sessionGeneration)
  do {
    try await job.save(
      from: storage, to: destination, approval: approval, control: DownloadControl(), validate: {},
      progress: { done, _ in
        if phase == "exit", done >= 18 << 20 {
          print("STOP with local original in progress")
          fflush(nil)
          Darwin._exit(81)
        }
      })
    #expect(phase == "resume")
  } catch is Failure where phase == "reject" {
    #expect(!FileManager.default.fileExists(atPath: destination.path))
  }
  #expect(await storage.statistics().requests == 0)
}
