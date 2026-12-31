#if DEBUG
  import AppKit
  import MountCore
  import SwiftUI

  @MainActor enum GoogleDriveCopyProbe {
    private static func render(_ flow: GoogleDriveCopyWindow, _ stage: String) async throws {
      try await Task.sleep(for: .milliseconds(75))
      guard let host = flow.window.contentView, host.frame.width <= 560, host.frame.height <= 600
      else { throw Failure("Google Drive window grew beyond bounds") }
      host.layoutSubtreeIfNeeded()
      try capture(
        GoogleDriveCopyView(flow: flow).frame(width: host.frame.width, height: host.frame.height),
        "google-drive-" + stage)
    }

    private static func wait(_ flow: GoogleDriveCopyWindow, for label: String? = nil) async throws {
      for _ in 0..<1300 {
        if let label {
          guard flow.working else { break }
          if flow.activity == label, let done = flow.fraction, done > 0 && done < 0.98 { return }
        } else if !flow.working {
          return
        }
        try await Task.sleep(for: .milliseconds(10))
      }
      throw Failure("Google Drive copy did not reach the expected state")
    }

    static func exercise(_ model: Manager, port: UInt16) async throws {
      var profile = Profile()
      profile.kind = .drive
      profile.name = "Mountly Lab"
      let draft = Account(profile)
      let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
      try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      defer { try? FileManager.default.removeItem(at: root) }
      try await CloudCopyWindowsProbe.exercise(model, service: .googleDrive, in: root)
      let original = try CloudApproval.preview(
        for: draft, base: root.appendingPathComponent("account")
      ).confirming(draft)
      let url = root.appendingPathComponent("Material.bin")
      let material = Data(repeating: 77, count: (5 << 20) + 113)
      try material.write(to: url, options: .withoutOverwriting)

      let client = root.appendingPathComponent("client.json")
      let settings = """
        {"installed":{"client_id":"123456789012-testclient.apps.googleusercontent.com",
        "auth_uri":"https://accounts.google.com/o/oauth2/auth","token_uri":"https://oauth2.googleapis.com/token",
        "client_secret":"synthetic","redirect_uris":["http://localhost"]}}
        """
      try Data(settings.utf8).write(to: client, options: .withoutOverwriting)
      let invalid = root.appendingPathComponent("invalid.json")
      try Data("{}".utf8).write(to: invalid, options: .withoutOverwriting)
      let other = root.appendingPathComponent("other.json")
      try Data(settings.replacingOccurrences(of: "-testclient.", with: "-second.").utf8)
        .write(to: other, options: .withoutOverwriting)
      let sample = GoogleDriveCopyWindow.suggestion("Relatório.pdf", marker: "LAB123")
      guard sample == "Relatório (Mountly LAB123).pdf" else {
        throw Failure("Extension or base name changed")
      }

      for mode in ["new", "dismiss", "outdated", "lost", "cancel", "pending", "paused", "sleep"] {
        var account = original
        if mode == "new" || mode == "cancel" || mode == "sleep" { account.profile.bandwidth = 1536 }
        var checks = 0
        let flow = GoogleDriveCopyWindow(model, connection: Summary(account.profile)) {
          checks += 1
          if mode == "outdated" && checks == 4 { throw ProfileList.mismatch }
          return account
        }
        let records = root.appendingPathComponent("records-" + mode, isDirectory: true)
        flow.probeBase = records
        _ = try model.copyWindows.resolve(flow.connection, mount: UUID()) { flow }
        defer { flow.window.close() }
        var approvals = 0
        flow.testGrant = { registration, current, attempt in
          approvals += 1
          if mode == "dismiss" { throw CancellationError() }
          var scenario = mode
          if mode == "pending" && approvals > 1 {
            guard attempt != nil else { throw Failure("New upload for uncertain copy") }
            switch approvals {
            case 2: throw CancellationError()
            case 3: scenario = "check-missing"
            case 4: scenario = "check-changed"
            default: scenario = "check-same"
            }
          }
          return try await GoogleDriveCopyAccess.preview(
            registration, for: current, checking: attempt, scenario: scenario, port: port)
        }
        guard flow.registration == nil, !flow.canAuthorize else {
          throw Failure("Saved registration")
        }
        if mode == "new" { try await render(flow, "start") }
        flow.preview(client, json: true)
        try await wait(flow)
        if mode == "new" {
          flow.preview(client)
          try await wait(flow)
          flow.authorize()
          guard flow.sameFile, !flow.canAuthorize, !flow.working, approvals == 0 else {
            throw Failure("JSON chosen as source")
          }
          try await render(flow, "same-file")
          flow.preview(other, json: true)
          try await wait(flow)
          flow.authorize()
          guard flow.registration?.id.contains("-second.") == true, flow.sameFile,
            !flow.canAuthorize, !flow.working, approvals == 0
          else { throw Failure("Previous JSON allowed as source after client change") }
          flow.preview(client, json: true)
          try await wait(flow)
        }

        flow.preview(url)
        try await wait(flow)
        guard flow.canAuthorize, flow.name.hasPrefix("Material (Mountly "),
          flow.name.hasSuffix(").bin")
        else {
          throw Failure("Missing selection or suggestion")
        }
        flow.name = "folder/file"
        flow.authorize()
        guard !flow.working, !flow.canAuthorize else { throw Failure("Accepted nested name") }
        flow.name = "Relatório 2026.bin"
        if mode == "new" {
          flow.preview(invalid, json: true)
          try await wait(flow)
          flow.authorize()
          guard flow.registration == nil, !flow.canAuthorize, !flow.working, approvals == 0,
            !flow.issue.isEmpty, flow.selection != nil, flow.name == "Relatório 2026.bin"
          else { throw Failure("Fell back to previous client or discarded document") }
          flow.preview(client, json: true)
          try await wait(flow)
          guard flow.canAuthorize, flow.issue.isEmpty else { throw Failure("Could not recover") }
          let injected = UUID()
          model.previewCopyMount(injected, at: root)
          flow.authorize()
          try await wait(flow)
          model.previewCopyMount(injected, at: nil)
          guard approvals == 0, flow.registration == nil, !flow.issue.isEmpty else {
            throw Failure("Opened a registration on a newly mounted volume")
          }
          flow.preview(client, json: true)
          try await wait(flow)
          flow.preview(url)
          try await wait(flow)
          flow.name = "Relatório 2026.bin"
          guard flow.canAuthorize, flow.issue.isEmpty else {
            throw Failure("Did not recover local client")
          }
          try await render(flow, "selection")
        }
        flow.authorize()
        flow.authorize()
        guard model.busy, !model.canReloadProfiles, !flow.windowShouldClose(flow.window) else {
          throw Failure("App failed to guard a running task")
        }
        try await wait(flow)
        guard approvals == 1, flow.issue.isEmpty else { throw Failure("Unexpected consent count") }
        if mode == "dismiss" {
          guard case .selection = flow.step, flow.selection != nil else {
            throw Failure("Selection discarded")
          }
          continue
        }
        guard case .review(let ticket) = flow.step, ticket.fileID == "Drive_id_" + mode else {
          throw Failure("Missing Google Drive review")
        }
        if mode == "new" {
          flow.preview(other, json: true)
          guard !flow.working, flow.registration?.id.contains("-testclient.") == true else {
            throw Failure("Client changed after review")
          }
          try await render(flow, "review")
        }
        if mode == "paused" {
          model.invalidateSessions()
          flow.confirm()
          guard !flow.working, case .selection = flow.step, flow.canAuthorize,
            !flow.issue.isEmpty, flow.name == "Relatório 2026.bin"
          else { throw Failure("Stale Drive permission or lost local selection") }
          continue
        }
        flow.confirm()
        flow.confirm()
        if mode == "sleep" {
          try await wait(flow, for: L("Conferindo o conteúdo no Google Drive…"))
          model.invalidateSessions()
          try await wait(flow)
          model.invalidateSessions()
          flow.confirm()
          guard !flow.working, !flow.detached, flow.issue.isEmpty,
            case .result(.uncertain, _) = flow.step, flow.selection == nil,
            try await CloudCopyRecord.count(for: flow.connection.id, base: records) == 1,
            try Data(contentsOf: url) == material
          else { throw Failure("Drive lost the pending receipt after session invalidation") }
          continue
        }
        if mode == "new" || mode == "cancel" {
          try await wait(flow, for: L("Enviando cópia ao Google Drive…"))
          if mode == "new" { try await render(flow, "upload") }
          try await wait(flow, for: L("Conferindo o conteúdo no Google Drive…"))
          if mode == "new" {
            try await render(flow, "checking")
          } else {
            flow.stop()
            guard flow.stopping, flow.fraction == nil else {
              throw Failure("Progress after cancellation")
            }
          }
        }
        try await wait(flow)
        guard flow.selection == nil, flow.fraction == nil, flow.activity.isEmpty else {
          throw Failure("Upload retained stale selection")
        }
        switch (mode, flow.step) {
        case ("new", .result(.created, _)), ("lost", .result(.matchingWithoutReceipt, _)),
          ("pending", .result(.uncertain, _)), ("cancel", .result(.uncertain, _)):
          guard flow.issue.isEmpty else { throw Failure("Unexpected UI error") }
        case ("outdated", .selection):
          guard !flow.issue.isEmpty else { throw Failure("Unreported account change") }
        default: throw Failure("Unexpected Google Drive outcome in " + mode)
        }
        try await render(flow, "outcome-" + mode)
        if mode == "pending" {
          try Data(repeating: 90, count: material.count).write(to: url, options: .atomic)
          flow.preview(invalid, json: true)
          try await wait(flow)
          flow.checkAttempt()
          flow.preview(url)
          guard case .result(.uncertain, "Drive_id_pending") = flow.step, !flow.working,
            flow.registration == nil, !flow.issue.isEmpty, approvals == 1, flow.selection == nil
          else { throw Failure("Invalid JSON replaced an uncertain attempt or reused a client") }
          flow.preview(client, json: true)
          try await wait(flow)
          try Data((settings + " ").utf8).write(to: client, options: .atomic)
          flow.checkAttempt()
          try await wait(flow)
          guard case .result(.uncertain, "Drive_id_pending") = flow.step,
            flow.registration == nil, !flow.issue.isEmpty, approvals == 1
          else { throw Failure("Changed client after uncertain attempt") }
          try Data(settings.utf8).write(to: client, options: .atomic)
          flow.preview(client, json: true)
          try await wait(flow)
          for round in 2...5 {
            flow.checkAttempt()
            flow.checkAttempt()
            flow.confirm()
            try await wait(flow)
            guard approvals == round, flow.selection == nil else {
              throw Failure("Attempt replayed")
            }
            if round < 5 {
              guard case .result(.uncertain, _) = flow.step, round == 2 || !flow.issue.isEmpty
              else {
                throw Failure("Uncertain attempt was lost")
              }
              if round == 3 { try await render(flow, "unavailable") }
            }
          }
          guard case .checked(.matches, "Drive_id_pending") = flow.step,
            try Data(contentsOf: url) == Data(repeating: 90, count: material.count)
          else { throw Failure("Did not check the bytes originally sent") }
          try await render(flow, "confirmed")
          let expected = flow.name
          flow.window.close()
          let resumed = GoogleDriveCopyWindow(model, connection: Summary(account.profile)) {
            account
          }
          var grants = 0
          resumed.testGrant = { registration, current, attempt in
            grants += 1
            guard attempt != nil else { throw Failure("Unexpected upload after restart") }
            if grants > 1 { throw CancellationError() }
            return try await GoogleDriveCopyAccess.preview(
              registration, for: current, checking: attempt, scenario: "check-recovered", port: port
            )
          }
          try await CloudCopyHistoryProbe.exercise(
            resumed, model: model, records: records, expected: expected,
            edited: url, original: material, grants: { grants },
            selectClient: { resumed.preview($0 ? client : other, json: true) },
            render: { try await render(resumed, $0) })
          guard try Data(contentsOf: url) == Data(repeating: 90, count: material.count) else {
            throw Failure("Recovered reference modified the edited original")
          }
          // Restore the fixture only after confirming the newer local edit survived.
          try material.write(to: url, options: .atomic)
        }
      }
      guard model.copyWindows.isEmpty else { throw Failure("Retained Drive copy window") }
      print(
        "PASS Google Drive UI consent, JSON selection, ID, progress, stale profile, pinning and cancellation"
      )
    }
  }
#endif
