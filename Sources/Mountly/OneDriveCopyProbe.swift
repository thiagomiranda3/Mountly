#if DEBUG
  import AppKit
  import MountCore
  import SwiftUI

  @MainActor enum OneDriveCopyProbe {
    private static func render(_ flow: OneDriveCopyWindow, _ phase: String) async throws {
      try await Task.sleep(for: .milliseconds(75))
      guard let host = flow.window.contentView, host.frame.width <= 550, host.frame.height <= 600
      else {
        throw Failure("OneDrive window grew beyond bounds")
      }
      host.layoutSubtreeIfNeeded()
      try capture(
        OneDriveCopyView(flow: flow).frame(width: host.frame.width, height: host.frame.height),
        "onedrive-" + phase)
    }

    private static func observe(_ flow: OneDriveCopyWindow, label: String, phase: String)
      async throws
    {
      for _ in 0..<1000 {
        if !flow.working { break }
        if flow.activity == label, let progress = flow.fraction, progress > 0 && progress < 0.98 {
          try await render(flow, phase)
          return
        }
        try await Task.sleep(for: .milliseconds(10))
      }
      throw Failure("No intermediate progress in " + phase)
    }

    private static func settle(_ flow: OneDriveCopyWindow) async throws {
      for _ in 0..<1000 {
        if !flow.working { return }
        try await Task.sleep(for: .milliseconds(10))
      }
      throw Failure("OneDrive window still busy")
    }

    static func exercise(_ model: Manager, port: UInt16) async throws {
      var profile = Profile()
      profile.name = "Mountly Lab"
      profile.kind = .onedrive
      let draft = Account(profile)
      let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
      try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
      defer { try? FileManager.default.removeItem(at: root) }
      try await CloudCopyWindowsProbe.exercise(model, service: .oneDrive, in: root)
      let login = try CloudApproval.preview(
        for: draft, base: root.appendingPathComponent("preview"))
      let original = try login.confirming(draft)
      let url = root.appendingPathComponent("Material.bin")
      let data = Data(repeating: 77, count: (5 << 20) + 113)
      try data.write(to: url, options: .withoutOverwriting)
      let modes = [
        "new", "dismiss", "outdated", "lost", "race", "corrupt", "review", "review-other",
        "review-missing", "review-cancel", "paused", "sleep",
      ]
      for mode in modes {
        var account = original
        if mode == "new" || mode == "review" { account.profile.bandwidth = 1536 }
        var calls = 0
        let flow = OneDriveCopyWindow(model, connection: Summary(account.profile)) {
          calls += 1
          if mode == "outdated", calls == 3 { throw ProfileList.mismatch }
          return account
        }
        let records = root.appendingPathComponent("records-" + mode, isDirectory: true)
        flow.probeBase = records
        _ = try model.copyWindows.resolve(flow.connection, mount: UUID()) { flow }
        defer { flow.window.close() }
        var logins = 0
        flow.testGrant = { login, current in
          logins += 1
          if mode == "dismiss" { throw CancellationError() }
          if mode == "corrupt", logins > 1 {
            if logins == 2 { throw CancellationError() }
            return try await login.previewApproval(
              code: logins == 3 ? "check-moved" : "check-same", for: current, port: port)
          }
          return try await login.previewApproval(code: mode, for: current, port: port)
        }

        if mode == "dismiss" {
          guard flow.rememberID, flow.clientID == "11111111-1234-4567-89ab-100000000001" else {
            throw Failure("Missing public application preference")
          }
          flow.rememberID = false
          flow.clientID = ""
        }
        guard !flow.rememberID, flow.clientID.isEmpty,
          Manager.defaults.object(forKey: OneDriveCopyWindow.preference(account.profile.id)) == nil
        else { throw Failure("Unexpected saved application ID") }
        if mode == "new" { try await render(flow, "start") }
        flow.preview(url)
        guard model.busy, !flow.windowShouldClose(flow.window) else {
          throw Failure("Unsafe close")
        }
        try await settle(flow)
        guard flow.selection != nil, flow.issue.isEmpty, !flow.canAuthorize else {
          throw Failure("Selection")
        }
        flow.clientID = "11111111-1234-4567-89ab-100000000001"
        flow.rememberID = mode == "new"
        flow.name = "Folder/File"
        flow.authorize()
        guard !flow.working, !flow.canAuthorize else { throw Failure("Nested file accepted") }
        flow.name = "Relatório 2026.bin"
        if mode == "new" { try await render(flow, "selection") }
        flow.authorize()
        flow.authorize()
        try await settle(flow)
        guard logins == 1, flow.issue.isEmpty else { throw Failure("Duplicate consent in \(mode)") }
        if mode == "dismiss" {
          guard case .selection = flow.step, flow.selection != nil else {
            throw Failure("Cancelled consent")
          }
          continue
        }
        guard case .review = flow.step else { throw Failure("Missing review") }
        if mode == "new" { try await render(flow, "review") }
        if mode == "paused" {
          model.invalidateSessions()
          flow.confirm(comparing: false)
          guard !flow.working, case .selection = flow.step, flow.canAuthorize,
            !flow.issue.isEmpty, flow.selection != nil
          else { throw Failure("Stale OneDrive permission or lost local selection") }
          continue
        }
        let compare = mode.hasPrefix("review")
        flow.confirm(comparing: compare)
        flow.confirm(comparing: !compare)
        guard model.busy else { throw Failure("Did not protect active operation") }
        if mode == "new" {
          try await observe(flow, label: L("Enviando cópia ao OneDrive…"), phase: "sending")
        }
        if mode == "new" || mode == "review" {
          try await observe(
            flow, label: L("Conferindo o conteúdo no OneDrive…"), phase: mode + "-reading")
        }
        if mode == "sleep" {
          try await observe(flow, label: L("Conferindo o conteúdo no OneDrive…"), phase: mode)
          model.invalidateSessions()
          try await settle(flow)
          model.invalidateSessions()
          flow.confirm(comparing: false)
          guard !flow.working, !flow.detached, flow.issue.isEmpty,
            case .result(.uncertain) = flow.step, flow.selection == nil,
            try await CloudCopyRecord.count(for: flow.connection.id, base: records) == 1,
            try Data(contentsOf: url) == data
          else { throw Failure("OneDrive lost the pending receipt after session invalidation") }
          continue
        }
        if mode == "review-cancel" {
          try await observe(flow, label: L("Conferindo o conteúdo no OneDrive…"), phase: mode)
          flow.stop()
          guard flow.stopping, flow.fraction == nil else {
            throw Failure("Late progress after stop")
          }
        }
        try await settle(flow)
        guard calls == 3 else { throw Failure("Missing final account check") }
        switch (mode, flow.step) {
        case ("new", .result(.created)), ("lost", .result(.matchingWithoutReceipt)),
          ("corrupt", .result(.uncertain)), ("review", .comparison(.matches)),
          ("review-other", .comparison(.different)), ("review-missing", .comparison(.absent)):
          guard flow.selection == nil, flow.issue.isEmpty else { throw Failure("Stale selection") }
        case ("review-cancel", .selection):
          guard flow.fraction == nil, flow.activity.isEmpty, flow.issue.isEmpty,
            flow.selection != nil
          else { throw Failure("Stale progress or selection after cancellation") }
        case ("outdated", .selection), ("race", .selection):
          guard !flow.issue.isEmpty else { throw Failure("Unreported conflict") }
        default: throw Failure("Unexpected OneDrive result in \(mode)")
        }
        try await render(flow, "outcome-" + mode)
        if mode == "corrupt" {
          let changed = Data(repeating: 90, count: data.count)
          try changed.write(to: url, options: .atomic)
          for attempt in 2...4 {
            flow.checkAttempt()
            flow.checkAttempt()
            flow.confirm(comparing: false)
            try await settle(flow)
            guard logins == attempt, flow.selection == nil,
              try Data(contentsOf: url) == changed
            else { throw Failure("Recheck touched the local edit") }
            if attempt < 4 {
              guard case .result(.uncertain) = flow.step, flow.issue.isEmpty == (attempt == 2)
              else { throw Failure("Original check lost after cancellation or changed folder") }
            }
          }
          guard case .checkedAttempt(.matches) = flow.step, flow.issue.isEmpty else {
            throw Failure("Did not check the attempted upload")
          }
          try await render(flow, "attempt-matches")
          let expected = flow.name
          flow.window.close()
          let resumed = OneDriveCopyWindow(model, connection: Summary(account.profile)) { account }
          var grants = 0
          resumed.testGrant = { login, current in
            grants += 1
            if grants > 1 { throw CancellationError() }
            return try await login.previewApproval(
              code: "check-recovered", for: current, port: port)
          }
          try await CloudCopyHistoryProbe.exercise(
            resumed, model: model, records: records, expected: expected,
            edited: url, original: data, grants: { grants },
            selectClient: {
              resumed.clientID =
                $0 ? "11111111-1234-4567-89ab-100000000001" : "22222222-1234-4567-89ab-100000000002"
            }, render: { try await render(resumed, $0) })
          guard try Data(contentsOf: url) == changed else {
            throw Failure("Recovered reference modified the edited original")
          }
          try data.write(to: url, options: .atomic)
          continue
        }
        flow.goBack()
        guard case .selection = flow.step, flow.name.isEmpty, flow.selection == nil,
          try Data(contentsOf: url) == data
        else { throw Failure("Original changed or stale review") }
      }
      guard model.copyWindows.isEmpty else { throw Failure("Retained OneDrive window") }
      print("PASS OneDrive UI consent, final profile check, conflicts, verification and single use")
    }
  }
#endif
