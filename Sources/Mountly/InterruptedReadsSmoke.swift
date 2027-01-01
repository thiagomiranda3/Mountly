#if DEBUG || MOUNTLY_BENCH
  import MountCore
  import SwiftUI

  // Use the bundled menu app, its real mount observer and the Finder
  // status provider. No keyboard events, dialog, clipboard or real account.
  @MainActor func exerciseInterruptedReads(_ model: Manager, ids: inout [UUID], lab: String)
    async throws
  {
    let env = ProcessInfo.processInfo.environment
    let folder = URL(filePath: lab, directoryHint: .isDirectory)
    let fm = FileManager.default
    guard folder.lastPathComponent.hasPrefix("mountly-warning-"),
      let hosts = env["MOUNTLY_TEST_HOSTS"],
      folder.deletingLastPathComponent().appending(component: "known").path == hosts,
      let value = env["MOUNTLY_WARNING_PORT"], let port = Int(value), (1...65535).contains(port),
      Journal.root.lastPathComponent == "TestPending", model.profiles.isEmpty,
      try fm.contentsOfDirectory(atPath: folder.path).isEmpty
    else { throw Failure("Expected a disposable SFTP test") }
    var p = Profile()
    p.kind = .sftp
    p.name = "ReadTest-" + String(p.id.uuidString.prefix(8))
    p.host = "127.0.0.1"
    p.port = port
    p.known = hosts
    p.user = "fixture"
    p.root = "Finder-SFTP"
    p.localDisk = false
    p.hiddenInFinder = true
    p.readOnly = true
    let id = p.id
    ids.append(id)
    try model.save(Account(p, secret: "test-only"))
    model.mount(Summary(p))
    for _ in 0..<300 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
    guard !model.busy, let point = model.mounts[id], let bridge = model.bridges[id],
      !bridge.isLocal, bridge.storage.profile.readOnly
    else { throw Failure("No test volume") }
    let names = ["CutLocal.bin", "CutRemote.bin"]
    let meter = bridge.storage.readActivity
    for name in names {
      let source = point.appending(component: name)
      let failed = folder.appending(component: "Failed-" + name)
      let refused = try await RecoveryIO.perform(for: id) {
        do {
          try FileManager.default.copyItem(at: source, to: failed)
          return false
        } catch {
          return !FileManager.default.fileExists(atPath: failed.path)
        }
      }
      guard refused else { throw Failure("A cut read returned a copy") }
      for _ in 0..<100 where model.readIssues[id]?.first?.matches(name) != true {
        try await Task.sleep(for: .milliseconds(20))
      }
      guard let notice = model.readIssues[id]?.first, notice.matches(name),
        notice.id == meter.interruption?.id, notice.cause == .unavailable,
        model.menuNeedsAttention
      else { throw Failure("Missing connection warning for " + name) }
    }
    let paths = names + ["Other/CutRemote.bin"]
    let marks = try await model.finderState(id, bridge: bridge, paths: paths)
    print("MENU SFTP after two cuts", marks)
    try capture(Panel(model: model).transfers.frame(width: 380, height: 480), "interrupted-reads")
    guard marks == [.failure, .failure, .none],
      let notices = model.readIssues[id], notices.compactMap(\.filename) == Array(names.reversed()),
      let last = notices.first
    else { throw Failure("An unrelated failure displaced a Finder badge") }
    meter.dismiss(last.id)
    for _ in 0..<100 where model.readIssues[id]?.first?.matches(names[0]) != true {
      try await Task.sleep(for: .milliseconds(20))
    }
    guard let first = model.readIssues[id]?.first, first.matches(names[0]),
      model.menuNeedsAttention,
      try await model.finderState(id, bridge: bridge, paths: paths) == [.failure, .none, .none]
    else { throw Failure("Dismissal affected another interrupted copy") }
    try Data().write(to: folder.appending(component: "restored"), options: .withoutOverwriting)
    for name in names {
      try await RecoveryIO.perform(for: id) {
        try FileManager.default.copyItem(
          at: point.appending(component: name), to: folder.appending(component: name))
      }
    }
    guard model.bridges[id] === bridge, meter.interruption?.id == first.id
    else { throw Failure("A new read silently dismissed an earlier failure") }
    meter.dismiss(first.id)
    for _ in 0..<100 where model.readIssues[id] != nil {
      try await Task.sleep(for: .milliseconds(20))
    }
    guard !model.menuNeedsAttention, model.readIssues[id] == nil,
      try await model.finderState(id, bridge: bridge, paths: paths) == [.none, .none, .none]
    else { throw Failure("Stale read indicators") }
    await model.eject(id)
    guard model.mounts[id] == nil, model.bridges[id] == nil else { throw Failure("Volume busy") }
    try model.remove(id)
    ids.removeLast()
    print("PASS menu and Finder, both SFTP cuts, independent dismissal, retry and eject")
    try await exerciseInterruptedSave(model, ids: &ids, folder: folder, template: p)
  }
#endif
