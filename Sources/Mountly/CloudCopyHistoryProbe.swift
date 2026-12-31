#if DEBUG
  import AppKit
  import MountCore

  /// Reopen with a new controller and a fresh mount after a lost reply.
  /// The only permitted operation on the server is a fresh comparison.
  @MainActor enum CloudCopyHistoryProbe {
    private static func settle(_ flow: CloudCopyWindow) async throws {
      for _ in 0..<1300 {
        if !flow.working { return }
        try await Task.sleep(for: .milliseconds(10))
      }
      throw Failure("History window still busy")
    }

    private static func pagination(
      _ flow: CloudCopyWindow, expected: BatchReceipts.Summary,
      render: (String) async throws -> Void
    ) async throws {
      let folder = expected.id.deletingLastPathComponent()
      let manager = FileManager.default
      let limit = BatchReceipts.HistoryPage.limit
      let names = (0..<(limit - 1)).map { _ in UUID().uuidString } + ["incomplete"]
      let extras = names.map { folder.appendingPathComponent($0, isDirectory: true) }
      for url in extras {
        try manager.createDirectory(
          at: url, withIntermediateDirectories: false,
          attributes: [.posixPermissions: 0o700])
      }
      flow.browseHistory()
      try await settle(flow)
      guard let page = flow.history?.page, page.total == limit + 1, page.index == 0,
        page.last == limit, let bad = page.records.first(where: { !$0.recognized }),
        let broken = page.records.first(where: { $0.recognized })
      else { throw Failure("Incomplete history pagination") }
      if flow.connection.kind == .dropbox {
        let archive = try await BatchReceipts.archive(base: flow.recordingBase)
        guard let saved = archive.folders.first else { throw Failure("Lost paged attempts") }
        try capture(
          ReceiptArchiveView(profiles: [], archive: archive, folder: saved, page: page),
          "cloud-records-full-page")
      }
      try await render("history-page")
      flow.openRecord(bad)
      flow.openRecord(expected)
      guard !flow.working else { throw Failure("Accepted a malformed or off-page reference") }
      flow.openRecord(broken)
      try await settle(flow)
      guard !flow.issue.isEmpty, flow.history?.record == nil else {
        throw Failure("Accepted a reference with missing contents")
      }
      flow.browseHistory(1)
      try await settle(flow)
      guard flow.history?.page.records.map(\.id) == [expected.id], flow.issue.isEmpty else {
        throw Failure("Incomplete records masked the original")
      }
      for url in extras { try manager.removeItem(at: url) }
      flow.browseHistory(1)
      try await settle(flow)
      guard flow.history?.page.index == 0, flow.previousCount == 1 else {
        throw Failure("Did not recover after the page count changed")
      }
    }

    static func exercise(
      _ flow: CloudCopyWindow, model: Manager, records: URL, expected: String,
      edited: URL, original: Data,
      grants: () -> Int, selectClient: ((Bool) -> Void)?,
      render: (String) async throws -> Void
    ) async throws {
      // The user no longer needs a profile or a mount to locate the folder.
      let archive = try await BatchReceipts.archive(base: records)
      guard let saved = archive.folders.first, archive.folders.count == 1,
        saved.id == flow.connection.id, !archive.unidentified,
        ReceiptSection.cloud.matches(flow.connection.kind)
      else { throw Failure("Missing offline cloud receipt folder") }
      let archivedPage = try await saved.history()
      guard archivedPage.total == 1, let first = archivedPage.records.first,
        try await saved.locate(first).path == first.id.path, grants() == 0
      else { throw Failure("Offline receipt lookup requested a login or lost the entry") }
      if flow.connection.kind == .dropbox {
        try capture(ReceiptArchiveView(profiles: [], archive: archive), "cloud-records-removed")
        try capture(
          ReceiptArchiveView(
            profiles: [flow.connection], archive: archive, folder: saved, page: archivedPage),
          "cloud-records-page")
      }
      let reference = records.deletingLastPathComponent().appendingPathComponent(
        "Salvo anteriormente — contrato em revisão.bin")
      try original.write(to: reference, options: .withoutOverwriting)
      defer { try? FileManager.default.removeItem(at: reference) }
      let check = ReceiptComparison()
      func select(_ file: URL, skipping: [URL] = []) {
        check.start(first, in: saved, mounts: { skipping }, selected: file, base: records)
      }
      select(edited)
      select(reference)
      await check.work?.value
      guard check.report?.outcome == .finished(false), grants() == 0 else {
        throw Failure("Offline comparison missed same-length edit, or accepted a second click")
      }
      if flow.connection.kind == .dropbox {
        try capture(
          ReceiptArchiveView(
            profiles: [], comparison: check.snapshot(), archive: archive, folder: saved,
            page: archivedPage),
          "cloud-records-different")
      }
      let ignored = reference.deletingLastPathComponent()
      select(reference, skipping: [ignored])
      await check.work?.value
      guard case .failed = check.report?.outcome else {
        throw Failure("Local mount refusal state: " + String(describing: check.report?.outcome))
      }
      select(edited)
      let stale = check.work
      check.clear()
      select(reference)
      await stale?.value
      await check.work?.value
      guard check.report?.outcome == .finished(true), grants() == 0,
        try Data(contentsOf: reference) == original
      else { throw Failure("Offline match lost on cancellation or caused authorization") }
      if flow.connection.kind == .dropbox {
        try capture(
          ReceiptArchiveView(
            profiles: [], comparison: check.snapshot(), archive: archive, folder: saved,
            page: archivedPage),
          "cloud-records-local")
      }
      check.clear()
      guard check.report == nil, check.work == nil else { throw Failure("Stale local match") }
      print("PASS local-only comparison of same-length edit, blocked disk, cancellation and match")
      flow.probeBase = records
      _ = try model.copyWindows.resolve(flow.connection, mount: UUID()) { flow }
      defer { flow.window.close() }
      await flow.updatePreviousCount()
      guard flow.previousCount == 1, flow.canBrowseHistory else {
        throw Failure("Reference lost after closing the window")
      }
      flow.browseHistory()
      try await settle(flow)
      guard let page = flow.history?.page, let row = page.records.first,
        page.total == 1, row.recognized, grants() == 0
      else { throw Failure("History list changed or triggered authorization") }
      try await render("history")
      try await pagination(flow, expected: row, render: render)
      flow.openRecord(row)
      flow.openRecord(row)
      try await settle(flow)
      guard let record = flow.history?.record, record.name == expected, grants() == 0,
        flow.issue.isEmpty, flow.selection == nil
      else { throw Failure("Unrecognized copy or unexpected authorization") }
      try await render("previous")
      if let selectClient {
        guard !flow.canCheckRecord else { throw Failure("Reused client from a prior window") }
        selectClient(false)
        try await settle(flow)
        guard flow.canCheckRecord else { throw Failure("Alternate client is malformed") }
        flow.checkRecord()
        try await settle(flow)
        guard !flow.issue.isEmpty, grants() == 0, flow.history?.record?.id == record.id,
          flow.history?.result == nil
        else { throw Failure("Wrong client reached the browser or lost the reference") }
        selectClient(true)
        try await settle(flow)
      }
      guard flow.canCheckRecord else { throw Failure("Unavailable comparison") }
      flow.checkRecord()
      flow.checkRecord()
      guard model.busy, !flow.windowShouldClose(flow.window) else {
        throw Failure("Unprotected history comparison")
      }
      try await settle(flow)
      guard grants() == (selectClient == nil ? 0 : 1), flow.history?.result == .matches,
        flow.selection == nil,
        flow.issue.isEmpty
      else { throw Failure("Original bytes did not match through a new window") }
      try await render("recovered")
      flow.checkRecord()
      if selectClient == nil { flow.stop() }
      let expectedGrants = selectClient == nil ? 0 : 2
      try await settle(flow)
      guard grants() == expectedGrants, flow.history?.result == nil, flow.issue.isEmpty,
        flow.history?.record?.id == record.id
      else { throw Failure("Cancelled comparison retained stale success") }
      let trash = records.appendingPathComponent("simulated-trash")
      flow.moveToTrash = { item in try await item.previewTrash(to: trash) }
      flow.approveRemoval = { _ in false }
      flow.removeRecord()
      try await settle(flow)
      guard !FileManager.default.fileExists(atPath: trash.path),
        flow.history?.record?.id == record.id, flow.issue.isEmpty
      else { throw Failure("Cancelled removal changed the reference") }
      flow.approveRemoval = { $0.id == record.id }
      flow.removeRecord()
      flow.removeRecord()
      try await settle(flow)
      guard FileManager.default.fileExists(atPath: trash.path),
        flow.history?.page.total == 0, flow.history?.record == nil,
        flow.previousCount == 0, flow.issue.isEmpty, grants() == expectedGrants
      else { throw Failure("Did not remove exactly the reviewed reference") }
      flow.closeHistory()
      guard flow.history == nil, flow.selection == nil, flow.name.isEmpty,
        flow.address.isEmpty, !model.busy
      else { throw Failure("Stale history after returning to selection") }
    }
  }
#endif
