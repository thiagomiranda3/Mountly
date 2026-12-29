#if DEBUG
  import MountCore
  import SwiftUI

  enum PendingMeter {
    @MainActor static var rendered = 0
    @MainActor static func waitForRows(after: Int, view: NSView) async throws {
      let limit = ContinuousClock.now + .seconds(6)
      while rendered == after && ContinuousClock.now < limit {
        try await Task.sleep(for: .milliseconds(5))
      }
      guard rendered > after else { throw Failure("Pending rows were not presented") }
      await Task.yield()
      view.layoutSubtreeIfNeeded()
    }

    static var opened: Int { PendingPage.opened }
    static func cpu() -> Int {
      var usage = rusage()
      _ = getrusage(RUSAGE_SELF, &usage)
      return Int(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1_000_000
        + Int(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec)
    }

    @MainActor static func run(_ model: Manager, count: Int) async throws {
      let fm = FileManager.default
      var p = Profile()
      p.kind = .ftp
      p.host = "127.0.0.1"
      p.allowPlain = true
      p.name = "Pending-Test"
      p.readOnly = false
      p.user = "fixture"
      let id = p.id
      let target = Journal.root.appendingPathComponent(id.uuidString)
      guard (1...5000).contains(count),
        Journal.root.lastPathComponent == "TestPending", !fm.fileExists(atPath: target.path)
      else { throw Failure("Missing isolated pending directory") }
      defer {
        model.copies[id] = nil
        try? fm.removeItem(at: target)
      }
      for i in 0..<count {
        let job = try Journal(
          profile: p, path: "Projeto-\(i)/Documento de teste \(i).txt", size: 5, version: "")
        try Data("local".utf8).write(to: job.file)
      }
      model.pending[id] = count
      let previous = rendered
      let initial = Self.opened
      let began = ContinuousClock.now
      let before = cpu()
      let view = NSHostingView(
        rootView: ScrollView {
          VStack(alignment: .leading, spacing: 12) { PendingRows(model: model, id: id) }
        }.frame(width: 336, height: 240).padding(16).background(
          Color(nsColor: .windowBackgroundColor)))
      view.frame.size = view.fittingSize
      view.layoutSubtreeIfNeeded()
      try await waitForRows(after: previous, view: view)
      let first = began.duration(to: .now)
      let cpuFirst = cpu() - before
      try await Task.sleep(for: .milliseconds(150))
      let listed = Self.opened - initial
      let updating = ContinuousClock.now
      let start = cpu()
      var job = CopyJob(id: id, path: "Documento", control: DownloadControl(), total: 100)
      for step in 1...12 {
        job.done = Int64(step)
        model.copies[id] = job
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        _ = view.fittingSize
        try await Task.sleep(for: .milliseconds(10))
      }
      let wall = updating.duration(to: .now)
      let cpuActive = cpu() - start
      let extra = Self.opened - initial - listed
      print(
        "PENDING count=\(count) first=\(first) cpu_us=\(cpuFirst) opened=\(listed) redraw=\(wall) cpu_us=\(cpuActive) reopened=\(extra)"
      )
      guard listed == min(count, PendingPage.limit), extra == 0 else {
        throw Failure("Redraw reopened a pending journal")
      }
      try savePreview(view, name: "pending-page")
      let reload = rendered
      // The folder count can stay the same while a record changes.
      model.pending[id] = count
      try await waitForRows(after: reload, view: view)
      guard Self.opened == initial + 2 * listed else {
        throw Failure("Expected exactly one reload of the visible page")
      }
      print("PASS pending rows, zero reopens on progress and one page on explicit refresh")
      let env = ProcessInfo.processInfo.environment
      if let seconds = env["MOUNTLY_PENDING_IDLE"].flatMap(Int.init), (1...300).contains(seconds) {
        model.copies[id] = nil
        try await Task.sleep(for: .seconds(1))
        let openedBefore = opened
        let start = cpu()
        var before = rusage()
        _ = getrusage(RUSAGE_SELF, &before)
        try await Task.sleep(for: .seconds(seconds))
        var after = rusage()
        _ = getrusage(RUSAGE_SELF, &after)
        let delta = cpu() - start
        guard opened == openedBefore else { throw Failure("Idle recovery view reopened journals") }
        print("IDLE pending seconds=\(seconds) cpu_us=\(delta) maxrss=\(before.ru_maxrss)...\(after.ru_maxrss) journal_reads=0")
      }
      withExtendedLifetime(view) {}
    }
  }
#endif
