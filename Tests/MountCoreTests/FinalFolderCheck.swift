import Foundation
import Synchronization
import Testing

@testable import MountCore

#if DEBUG
  @Test func folderVerifiesAgainEvenAfterQuickPause() async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    var p = Profile()
    p.name = "Folder"
    p.kind = .demo
    let store = try Storage(Account(p))
    let dest = root.appendingPathComponent("copy")
    let calls = Mutex(0)
    let control = DownloadControl()
    control.observeFolderVerification { state in
      calls.withLock { $0 += 1 }
      state.pause()
      state.resume()
      state.observeFolderVerification { _ in calls.withLock { $0 += 1 } }
    }
    try await store.downloadFolder(
      "", to: dest, control: control, selection: ["Leia-me.txt": false]
    ) { _, _ in }
    #expect(calls.withLock { $0 } == 2)
    #expect(try Data(contentsOf: dest.appendingPathComponent("Leia-me.txt")) == Demo.hello)
    #expect(!FileManager.default.fileExists(atPath: FolderCopy.staging(dest).path))
  }

  enum LateEdit: CaseIterable, Sendable {
    case sameSize, identicalFile, extraName, paused, cancel
  }

  /// The edit happens after a complete digest pass, just before the
  /// application would normally expose the entire directory in Finder.
  @Test(arguments: LateEdit.allCases)
  func folderCatchesLateEdits(_ edit: LateEdit) async throws {
    let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    var p = Profile()
    p.name = "Folder"
    p.kind = .demo
    let store = try Storage(Account(p))
    let dest = root.appendingPathComponent("copy")
    let tree = FolderCopy.staging(dest).appendingPathComponent("contents")
    let file = tree.appendingPathComponent("Leia-me.txt")
    let extra = tree.appendingPathComponent("additional")
    let saved = root.appendingPathComponent("original")
    let replacement = Data(repeating: 81, count: Demo.hello.count)
    let calls = Mutex(0)
    let control = DownloadControl()
    control.observeFolderVerification { state in
      calls.withLock { $0 += 1 }
      let fm = FileManager.default
      do {
        switch edit {
        case .sameSize:
          let when = try #require(
            file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
          try replacement.write(to: file)
          try fm.setAttributes([.modificationDate: when], ofItemAtPath: file.path)
        case .identicalFile:
          try fm.moveItem(at: file, to: saved)
          try fm.copyItem(at: saved, to: file)
        case .extraName:
          try replacement.write(to: extra, options: .withoutOverwriting)
        case .paused:
          state.pause()
          Task {
            defer { state.resume() }
            do {
              let end = ContinuousClock.now.advanced(by: .seconds(5))
              while state.parkedCount == 0 {
                guard ContinuousClock.now < end else {
                  Issue.record("No paused copy")
                  return
                }
                try await Task.sleep(for: .milliseconds(5))
              }
              try replacement.write(to: file)
            } catch { Issue.record(error) }
          }
        case .cancel: state.cancel()
        }
      } catch { Issue.record(error) }
    }
    do {
      try await store.downloadFolder(
        "", to: dest, control: control, selection: ["Leia-me.txt": false]
      ) { _, _ in }
      Issue.record("Published after final edit \(edit)")
    } catch is CancellationError { #expect(edit == .cancel) } catch let error as Failure {
      #expect(error.status == 412, "\(error)")
    }
    #expect(calls.withLock { $0 } == 1)
    #expect(!FileManager.default.fileExists(atPath: dest.path))
    let expected = edit == .sameSize || edit == .paused ? replacement : Demo.hello
    #expect((try? Data(contentsOf: file)) == expected)
    if edit == .extraName { #expect((try? Data(contentsOf: extra)) == replacement) }
    if edit == .identicalFile { #expect((try? Data(contentsOf: saved)) == Demo.hello) }
  }
#endif
