#if DEBUG
  import Foundation
  import MountCore

  @MainActor enum EjectionProbe {
    private static var changed: String {
      L("O volume mudou. Confira as edições e tente ejetar novamente.")
    }

    private static func mustRefuse(
      _ model: Manager, _ id: UUID, messages: [String],
      attempt: () async throws -> Void
    ) async throws {
      let point = model.mounts[id]
      let bridge = model.bridges[id]
      do {
        try await attempt()
      } catch let failure as Failure where messages.contains(failure.message) {
        guard point != nil, model.mounts[id] == point, model.bridges[id] === bridge,
          model.working[id] == nil
        else { throw Failure("Ejection changed the volume") }
        return
      }
      throw Failure("Accepted obsolete ejection")
    }

    static func justSaved(_ model: Manager, id: UUID) async throws {
      try await mustRefuse(
        model, id,
        messages: [
          changed, EjectionNotice.uploads.title, EjectionNotice.pending.title,
        ]
      ) {
        try await model.shortcutEject(id)
      }
      print("PASS shortcut refused an immediate eject after save without a dialog")
    }

    static func whileConfirming(_ model: Manager, id: UUID) async throws {
      guard let bridge = model.bridges[id], Journal.root.lastPathComponent == "TestPending"
      else { throw Failure("Not a temporary test mount") }
      let job = CopyJob(id: id, path: "Draft.txt", control: DownloadControl())
      let transfer = L("Conclua a transferência antes de ejetar.")
      let requests = await bridge.storage.statistics().requests
      var asked = false
      do {
        try await model.ejectChecked(id) { warning in
          asked = warning == .uploads && model.working[id] != nil
          return false
        }
        throw Failure("Ignored cancellation")
      } catch is CancellationError {}
      guard asked, model.working[id] == nil, model.mounts[id] != nil else {
        throw Failure("Cancellation detached a volume or leaked a reservation")
      }

      for second in [false, true] {
        defer {
          model.copies[id] = nil
          model.secondaryCopies[id] = nil
        }
        try await mustRefuse(model, id, messages: [transfer]) {
          try await model.ejectChecked(id) { _ in
            if second { model.secondaryCopies[id] = job } else { model.copies[id] = job }
            return true
          }
        }
      }

      let key = UUID()
      do {
        defer { model.changed(id, UploadEvent(id: key, path: "Server", stage: .confirmed)) }
        try await mustRefuse(model, id, messages: [transfer]) {
          try await model.ejectChecked(id) { _ in
            model.changed(id, UploadEvent(id: key, path: "Server", stage: .receiving))
            return true
          }
        }
      }
      let content = Data("local recovery".utf8)
      var receipt: Journal?
      defer {
        if let receipt { try? FileManager.default.removeItem(at: receipt.folder) }
      }
      try await mustRefuse(model, id, messages: [changed]) {
        try await model.ejectChecked(id) { warning in
          guard warning == .uploads, receipt == nil else { throw Failure("Unexpected dialog") }
          let record = try Journal(
            profile: bridge.storage.profile, path: "private.txt",
            size: Int64(content.count), version: "")
          receipt = record
          try content.write(to: record.file)
          return true
        }
      }
      guard let receipt, try Data(contentsOf: receipt.file) == content,
        await bridge.storage.statistics().requests == requests
      else { throw Failure("Ejection changed the journal or contacted the server") }
      print("PASS eject rechecked primary and secondary copies, late upload and new journal")
    }

    static func changeDraft(
      _ model: Manager, id: UUID, session: EditSession, initial: UUID,
      save: @escaping () throws -> Void
    ) async throws {
      try await mustRefuse(model, id, messages: [changed]) {
        try await model.ejectChecked(id) { warning in
          guard warning == .uploads else { throw Failure("Missing automatic upload warning") }
          try save()
          for _ in 0..<50 where session.drafts.review.paths["Draft.txt"] == initial {
            try await Task.sleep(for: .milliseconds(100))
          }
          return true
        }
      }
    }

    static func reset(_ model: Manager, id: UUID) async throws {
      try await mustRefuse(model, id, messages: [changed]) {
        try await model.ejectChecked(id) { _ in
          model.invalidateSessions()
          return true
        }
      }
      print("PASS session reset invalidated ejection approval")
    }
  }
#endif
