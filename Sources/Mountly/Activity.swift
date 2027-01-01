import MountCore
import SwiftUI

struct CopyJob: Identifiable {
  let id: UUID, path: String, control: DownloadControl
  var done: Int64 = 0, total: Int64 = 0
  var lastRefresh = ContinuousClock.now
  var paused = false, stopping = false
  var outcome: CopyResult?
  var phase = CopyPhase.transferring
  var reviewMeter: S3ReviewMeter?
  var indicatorPaths = [String]()
  var preparingOffline = false
  var rate = TransferRate()
}

extension TransferRate {
  func estimate(remaining bytes: Int64) -> String? {
    guard let speed = bytesPerSecond, bytes > 0 else { return nil }
    var text =
      ByteCountFormatter.string(fromByteCount: Int64(min(speed, 1e18)), countStyle: .file) + "/s"
    if let duration = remaining(bytes) {
      text +=
        " · ≈ "
        + duration.formatted(
          .units(
            allowed: [.hours, .minutes, .seconds],
            width: .abbreviated, maximumUnitCount: 2))
    }
    return text
  }
}

struct UploadProgress {
  let path: String
  let started = ContinuousClock.now
  var done: Int64 = 0, total: Int64 = 0
  var rate = TransferRate()
  var status = L("Recebendo…")

  private(set) var preparation: UploadPreparation?
  private(set) var sending = false
  private(set) var readBack: Int64?

  mutating func observe(_ sample: UploadSample) -> Bool {
    switch sample {
    case .preparing(let value):
      guard !sending, value.bytes >= 0 else { return false }
      if let previous = preparation {
        guard previous.phase.rawValue <= value.phase.rawValue,
          previous.phase != value.phase || previous.bytes < value.bytes
        else { return false }
      }
      if let size = value.total {
        guard size >= value.bytes, total == 0 || total == size else { return false }
        total = size
      }
      preparation = value
      status = value.label
    case .sending(let bytes, let size):
      guard readBack == nil, bytes >= done, bytes <= size, total == 0 || total == size,
        !sending || bytes > done
      else { return false }
      preparation = nil
      sending = true
      done = bytes
      total = size
      rate.observe(bytes)
      status =
        bytes == size
        ? L("Aguardando confirmação…")
        : L("Enviando ") + "\(min(99, Int(100 * Double(bytes) / Double(size))))%"
    case .reading(let bytes, let size):
      guard bytes >= 0, bytes <= size, bytes > (readBack ?? -1),
        total == 0 || total == size, done <= size
      else { return false }
      // The main queue can first see this job during verification.
      // Count the completed upload only once, never the GET as a PUT.
      done = size
      total = size
      sending = true
      preparation = nil
      readBack = bytes
      rate = TransferRate()
      status =
        bytes == size
        ? L("Aguardando confirmação…")
        : L("Conferindo os dados no servidor") + " · "
          + String(Int(100 * Double(bytes) / Double(size))) + "%"
    }
    return true
  }
}

extension UploadPreparation {
  fileprivate var label: String {
    let action =
      switch phase {
      case .receiving: L("Recebendo no Mac")
      case .saving: L("Salvando cópia local")
      case .checkingSource: L("Calculando SHA-256 do original")
      case .copyingSnapshot: L("Preparando a cópia de envio")
      case .checkingSnapshot: L("Conferindo SHA-256 da cópia")
      case .checkingDestination: L("Conferindo o destino")
      }
    if let total, total > 0 {
      return action + " · \(Int(100 * Double(bytes) / Double(total)))%"
    }
    if bytes > 0 {
      return action + " · " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
    return action + "…"
  }
}

struct ActivityItem: Identifiable {
  let id = UUID(), time = Date()
  let text: String
}

extension Manager {
  func remember(_ text: String) {
    history.insert(ActivityItem(text: text), at: 0)
    if history.count > 30 { history.removeLast() }
  }
  func presign(_ summary: Summary, source: String? = nil) {
    let id = summary.id
    do {
      guard summary.kind == .s3, working[id] == nil else { return }
      let origin = try MountedOrigin(self, id: id)
      Task {
        do {
          try origin.requireMounted(self)
          let path: String
          if let source {
            path = source
          } else {
            guard let selected = try await choosePath(origin) else { return }
            path = selected
          }
          guard working[id] == nil else { throw Failure(L("Volume ocupado.")) }
          let dialog = NSAlert()
          dialog.messageText = L("Copiar link temporário do S3?")
          dialog.informativeText = L(
            "Quem tiver o link poderá baixar o arquivo por até 15 minutos. O link ficará na área de transferência. Requer AWS CLI."
          )
          dialog.addButton(withTitle: L("Copiar link"))
          dialog.addButton(withTitle: L("Cancelar"))
          guard dialog.runModal() == .alertFirstButtonReturn else { return }
          try origin.requireMounted(self)
          guard working[id] == nil else { throw Failure(L("Volume ocupado.")) }
          let phase = L("Gerando link…")
          working[id] = phase
          defer { if working[id] == phase { working[id] = nil } }
          let account = try await accountForRead(summary)
          try origin.requireMounted(self)
          let storage = try origin.bridge?.storage ?? Storage(account)
          guard storage.profile.favoritesKey == account.profile.favoritesKey
          else { throw ProfileList.mismatch }
          let realPath = source != nil ? path : try await origin.bridge?.remotePath(path) ?? path
          try origin.requireMounted(self)
          let key = try await storage.filePath(realPath)
          try origin.requireMounted(self)
          let link = try await account.link(key)
          try await publishLink(link, profile: account.profile, from: origin, to: .general)
          remember(L("Link temporário copiado"))
        } catch is CancellationError {} catch { alert = error.localizedDescription }
      }
    } catch { alert = error.localizedDescription }
  }

  func publishLink(
    _ link: URL, profile: Profile, from origin: MountedOrigin, to board: NSPasteboard
  ) async throws {
    try origin.requireMounted(self)
    try await checkProfilesForRead()
    try origin.requireMounted(self)
    guard profile.kind == .s3, origin.id == profile.id,
      favoriteKeys[origin.id] == profile.favoritesKey,
      profiles.first(where: { $0.id == origin.id })?.matches(profile) == true
    else { throw ProfileList.mismatch }
    board.clearContents()
    guard board.setString(link.absoluteString, forType: .string) else {
      throw Failure(L("Não foi possível copiar o link."))
    }
  }

  func copyOffline(
    _ id: UUID, source: String? = nil, version: S3Revision? = nil, folder: Bool = false,
    selection: [String: Bool]? = nil
  ) {
    do {
      let origin = try CopyOrigin(self, id: id)
      try origin.requireAvailable(self)
      Task {
        do {
          try origin.requireAvailable(self)
          let path: String
          if let source {
            path = source
          } else {
            guard let selected = try await choosePath(origin.mount) else { return }
            path = selected
          }
          try origin.requireAvailable(self)
          let save = offlinePanel(
            origin.bridge.storage, path: path, version: version, folder: folder,
            selection: selection)
          guard let dest = try await chooseURL(save, on: origin.mount) else { return }
          if version == nil, folder || (selection == nil && origin.bridge.storage.profile.kind.web)
          {
            try origin.requireAvailable(self)
            let remote = try await source == nil ? origin.bridge.remotePath(path) : path
            let reviewed = try await reviewCopyDestination(
              origin, path: remote, destination: dest, isFolder: folder,
              ask: { offer in
                let panel = ResumeChoicePanel(offer)
                _ = try await self.chooseURL(panel, on: origin.mount)
                return panel.answer
              },
              choose: { offer in
                let next = self.offlinePanel(
                  origin.bridge.storage, path: path, version: nil, folder: folder,
                  selection: selection)
                next.directoryURL = offer.file.deletingLastPathComponent()
                next.nameFieldStringValue = offer.alternative
                return try await self.chooseURL(next, on: origin.mount)
              })
            guard let reviewed else { return }
            try await startCopy(
              origin, path: remote, dest: reviewed.file, folder: folder, selection: selection,
              reviewed: reviewed.approval)
            return
          }
          try await startCopy(
            origin, path: path, dest: dest, fromPicker: source == nil, version: version,
            folder: folder, selection: selection)
        } catch is CancellationError {} catch { alert = error.localizedDescription }
      }
    } catch { alert = error.localizedDescription }
  }

  private func offlinePanel(
    _ storage: Storage, path: String, version: S3Revision?, folder: Bool, selection: [String: Bool]?
  ) -> NSSavePanel {
    let save = NSSavePanel()
    save.directoryURL = URL.downloadsDirectory
    save.nameFieldStringValue = path.remoteName ?? L("Arquivo")
    save.message = L("Salve uma cópia independente em uma pasta local. Escolha um nome novo.")
    if let version {
      let name = save.nameFieldStringValue as NSString
      let ext = name.pathExtension
      save.nameFieldStringValue =
        name.deletingPathExtension + "-"
        + String(Int(version.entry.modified.timeIntervalSince1970))
        + (ext.isEmpty ? "" : "." + ext)
    } else if folder {
      if selection != nil { save.nameFieldStringValue = L("Seleção do Finder") }
      save.message = L(
        "Escolha um nome novo para a pasta. Para retomar, use o mesmo nome e local. A pasta só aparecerá após a conferência de todos os arquivos."
      )
    } else if storage.profile.kind.web {
      save.message = L(
        "Escolha um nome novo. Para retomar uma cópia interrompida, escolha a mesma pasta e o mesmo nome."
      )
    }
    if storage.profile.kind == .crypt {
      save.message +=
        " " + L("A cópia e os arquivos temporários no destino ficarão sem criptografia.")
    }
    return save
  }

  func startCopy(
    _ origin: CopyOrigin, path: String, dest: URL, fromPicker: Bool = false,
    version: S3Revision? = nil, folder: Bool = false, selection: [String: Bool]? = nil,
    reviewed: CopyApproval? = nil
  ) async throws {
    let approval: CopyApproval
    if let reviewed {
      try origin.requireAvailable(self)
      approval = reviewed
    } else {
      approval = try await origin.approve(self, file: dest)
    }
    let storage = origin.bridge.storage
    let id = origin.id
    let display = selection.map { L("Seleção do Finder") + " · " + String($0.count) } ?? path
    let indicators = selection.map { $0.keys.map { path.appendingRemote($0) } }
      ?? (version == nil && !fromPicker ? [path] : [])
    runCopy(storage, dest: dest, display: display, indicators: indicators) { [self] control, report in
      try origin.requireAvailable(self, control: control)
      let realPath = fromPicker ? try await origin.bridge.remotePath(path) : path
      try origin.requireAvailable(self, control: control)
      if fromPicker, version == nil { copies[id]?.indicatorPaths = [realPath] }
      if folder {
        try await storage.downloadFolder(
          realPath, to: dest, control: control, selection: selection, approval: approval,
          progress: report)
      } else {
        try await storage.download(
          realPath, to: dest, control: control, verifiedCopy: true, version: version,
          approval: approval, progress: report)
      }
    }
  }

  func savePrevious(_ record: PendingUpload, id: UUID) {
    // The page provided the preview. savePrevious checks the live receipt
    // again off the main actor before contacting the remote.
    guard let origin = try? CopyOrigin(self, id: id), canReviewPending(id) else { return }
    let storage = origin.bridge.storage
    let save = NSSavePanel()
    save.directoryURL = URL.downloadsDirectory
    save.nameFieldStringValue = L("Anterior") + " - " + (record.path as NSString).lastPathComponent
    save.message = L(
      "Escolha um nome novo. O Mountly vai conferir a cópia do servidor com o SHA-256 registrado antes do envio. A pendência e o servidor ficarão intactos."
    )
    savePending(save, id: id, on: origin.mount, phase: L("Verificando pendência…")) {
      [self] dest, folder in
      try origin.requireAvailable(self, working: L("Verificando pendência…"))
      let approval = CopyApproval(dest, in: folder, from: storage, generation: origin.generation)
      startPreviousCopy(storage, record: record, dest: dest, approval: approval)
    }
  }

  func startPreviousCopy(
    _ storage: Storage, record: PendingUpload, dest: URL, approval: CopyApproval
  ) {
    let display = L("Cópia anterior") + " · " + record.path
    runCopy(storage, dest: dest, display: display, indicators: []) { control, report in
      try await record.savePrevious(
        using: storage, to: dest, control: control, approval: approval, progress: report)
    }
  }

  typealias CopyProgress = @Sendable (Int64, Int64) -> Void
  func runCopy(
    _ storage: Storage, dest: URL, display: String, indicators: [String], queued: UUID? = nil,
    perform: @escaping @MainActor (DownloadControl, @escaping CopyProgress) async throws -> Void
  ) {
    guard let job = reserveCopy(for: storage.profile.id, display: display, indicators: indicators)
    else { return }
    let receipt = storage.profile.kind == .crypt ? storage.profile.name : dest.lastPathComponent
    Task { await executeCopy(job, receipt: receipt, queued: queued, perform: perform) }
  }

  /// Reserve synchronously so neither the queue nor a second picker can race a
  /// newly started copy. Recovery can then run it inside its cancellable task.
  func reserveCopy(for id: UUID, display: String, indicators: [String]) -> CopyJob? {
    guard copies[id] == nil else { return nil }
    let job = CopyJob(id: id, path: display, control: DownloadControl(), indicatorPaths: indicators)
    copies[id] = job
    return job
  }

  func executeCopy(
    _ job: CopyJob, receipt: String, queued: UUID? = nil,
    perform: @MainActor (DownloadControl, @escaping CopyProgress) async throws -> Void
  ) async {
    let id = job.id, control = job.control
    let updates = copyUpdates(id, control: control)
    var completed = false
    defer {
      updates.finish()
      if copies[id]?.control === control { copies[id] = nil }
      if let queued {
        copyQueue.finish(queued, completed: completed)
        advanceCopyQueue()
      }
    }
    do {
      try await perform(control, updates.report)
      completed = true
      remember(L("Cópia verificada e salva · ") + receipt)
    } catch is CancellationError {
      remember(L("Cópia cancelada · ") + receipt)
    } catch {
      alert = (queued == nil ? "" : L("Fila pausada.") + " ") + error.localizedDescription
      remember(L("Falha na cópia · ") + receipt)
    }
  }
  func prepareOffline(_ session: EditSession, id: UUID, selection: Set<String>? = nil) {
    guard bridges[id]?.edits === session, working[id] == nil, copies[id] == nil else { return }
    let control = DownloadControl()
    let name = bridges[id]?.storage.profile.name ?? ""
    copies[id] = CopyJob(id: id, path: L("Uso offline") + " · " + name, control: control,
      indicatorPaths: Array((selection ?? []).prefix(256)), preparingOffline: true)
    let updates = copyUpdates(id, control: control)
    Task {
      defer {
        updates.finish()
        if copies[id]?.control === control { copies[id] = nil }
      }
      do {
        try await session.prepareOffline(
          selection: selection, control: control, progress: updates.report)
        remember(
          (selection == nil ? L("Disponível offline") : L("Originais selecionados no Mac")) + " · "
            + name)
      } catch is CancellationError {
        remember(L("Cópia cancelada · ") + name)
      } catch {
        alert = error.localizedDescription
        remember(L("Falha na cópia · ") + name)
      }
    }
  }
  func updateCopy(
    _ id: UUID, phase: CopyPhase, control: DownloadControl, secondary: Bool = false
  ) {
    guard var job = secondary ? secondaryCopies[id] : copies[id],
      job.control === control, job.outcome == nil, job.phase != phase
    else { return }
    job.phase = phase
    job.rate = TransferRate()
    if secondary { secondaryCopies[id] = job } else { copies[id] = job }
  }
  func copyUpdates(_ id: UUID, control: DownloadControl, secondary: Bool = false) -> CopyUpdates {
    CopyUpdates(
      control: control,
      phase: { [weak self, weak control] phase in
        guard let control else { return }
        self?.updateCopy(id, phase: phase, control: control, secondary: secondary)
      }
    ) { [weak self, weak control] done, total in
      guard let self, let control else { return }
      self.updateCopy(id, done, total, control: control, secondary: secondary)
    }
  }

  private func updateCopy(
    _ id: UUID, _ done: Int64, _ total: Int64, control: DownloadControl, secondary: Bool
  ) {
    guard var job = secondary ? secondaryCopies[id] : copies[id],
      job.control === control, job.outcome == nil
    else { return }
    if job.total == total && job.done == done { return }
    if done < total && job.done > 0 && job.lastRefresh.duration(to: .now) < .milliseconds(150) {
      return
    }
    job.lastRefresh = .now
    job.done = done
    job.total = total
    if !job.paused && job.phase == .transferring { job.rate.observe(done) }
    if secondary { secondaryCopies[id] = job } else { copies[id] = job }
  }
  func recover(_ record: PendingUpload, id: UUID) {
    guard let storage = bridges[id]?.storage, storage.profile.canWrite,
      canReviewPending(id), record.matches(storage.profile)
    else { return }
    let approval = storage.currentSession
    let dialog = NSAlert()
    dialog.messageText = L("Enviar como uma nova cópia?")
    dialog.informativeText =
      L(
        "A versão original e a pendência serão preservadas. Confira o novo arquivo antes de remover a pendência."
      )
    dialog.addButton(withTitle: L("Enviar cópia"))
    dialog.addButton(withTitle: L("Cancelar"))
    guard dialog.runModal() == .alertFirstButtonReturn, bridges[id]?.storage === storage
    else { return }
    runPendingAction(id, status: L("Recuperando…")) { [self] in
      guard bridges[id]?.storage === storage else { return }
      let path = try await record.recover(using: storage, approved: approval)
      remember(L("Recuperado · ") + path)
    }
  }

}

struct CopyProgress: View {
  @ObservedObject var model: Manager
  let job: CopyJob
  var body: some View {
    SingleCopyProgress(model: model, job: job, other: false)
    if let second = model.secondaryCopies[job.id] {
      SingleCopyProgress(model: model, job: second, other: true)
    }
  }
}

private struct SingleCopyProgress: View {
  @ObservedObject var model: Manager
  let job: CopyJob
  let other: Bool
  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack {
        Text(job.path).lineLimit(1).truncationMode(.middle)
        Spacer()
        if let outcome = job.outcome {
          switch outcome {
          case .saved: Label(L("Salvo neste Mac"), systemImage: "checkmark.circle")
          case .cancelled: Text(L("Cancelado"))
          case .failed(let message):
            Text(L("Sem confirmação")).foregroundStyle(.orange).help(message)
          }
        } else if job.stopping {
          Text(L("Cancelando…"))
        } else {
          icon(job.paused ? "play.fill" : "pause.fill", job.paused ? L("Continuar") : L("Pausar")) {
            if job.paused { job.control.resume() } else { job.control.pause() }
            if other {
              model.secondaryCopies[job.id]?.rate = TransferRate()
              model.secondaryCopies[job.id]?.paused.toggle()
            } else {
              model.copies[job.id]?.rate = TransferRate()
              model.copies[job.id]?.paused.toggle()
            }
          }
          icon("xmark.circle", L("Cancelar cópia")) {
            if other {
              model.secondaryCopies[job.id]?.stopping = true
            } else {
              model.copies[job.id]?.stopping = true
            }
            job.control.cancel()
          }
        }
      }
      if let meter = job.reviewMeter {
        S3ReviewDetails(meter: meter)
        if job.paused && !job.stopping {
          Text(L("Pausa após o item em curso")).font(.caption).foregroundStyle(.secondary)
        }
      } else if case .checkingLocal(let checked, let saved) = job.phase, job.outcome == nil {
        ProgressView(value: Double(checked), total: Double(max(1, saved)))
          .accessibilityLabel(L("Conferindo os dados no Mac"))
        Text(
          L("Conferindo os dados no Mac") + " · "
            + StoredOriginals.formattedSize(checked) + " / " + StoredOriginals.formattedSize(saved)
        )
        .font(.caption).monospacedDigit()
      } else {
        ProgressView(value: Double(job.done), total: Double(max(1, job.total)))
        Text(
          ByteCountFormatter.string(fromByteCount: job.done, countStyle: .file) + " / "
            + ByteCountFormatter.string(fromByteCount: job.total, countStyle: .file)
        ).font(.caption).foregroundStyle(.secondary)
        if job.outcome == nil && !job.paused && !job.stopping {
          switch job.phase {
          case .checkingLocal: EmptyView()
          case .waitingForReader:
            Text(L("Aguardando o canal de leitura…")).font(.caption)
          case .checkingServer(let checked, let size):
            let percent = min(99, Int(100 * Double(checked) / Double(max(1, size))))
            Text(L("Conferindo a origem") + " · " + String(percent) + "%")
              .font(.caption).monospacedDigit()
          case .checkingPrefix(let checked, let saved):
            let percent = min(99, Int(100 * Double(checked) / Double(max(1, saved))))
            Text(L("Conferindo a parte salva") + " · " + String(percent) + "%")
              .font(.caption).monospacedDigit()
          case .transferring:
            if job.done == job.total && job.total > 0 {
              Text(L("Conferindo os dados…")).font(.caption)
            } else if let estimate = job.rate.estimate(remaining: job.total - job.done) {
              Text(estimate).font(.caption).monospacedDigit()
            }
          }
        }
      }
    }
  }
}

struct UploadDetails: View {
  let job: UploadProgress
  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(job.path).lineLimit(1).truncationMode(.middle)
      let displayed = job.readBack ?? job.preparation?.bytes ?? job.done
      let size = job.preparation == nil ? job.total : job.preparation?.total ?? 0
      if size > 0 {
        ProgressView(value: Double(displayed), total: Double(size))
        Text(
          ByteCountFormatter.string(fromByteCount: displayed, countStyle: .file) + " / "
            + ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        )
        .font(.caption).foregroundStyle(.secondary)
      }
      Text(
        [job.status, job.rate.estimate(remaining: job.total - job.done)]
          .compactMap { $0 }.joined(separator: " · ")
      ).font(.caption).monospacedDigit()
    }
  }
}

struct VolumeTransferSummary: View {
  let progress: VolumeProgress

  init(copy: CopyJob?, other: CopyJob? = nil, uploads: [UUID: UploadProgress]) {
    var result = VolumeProgress()
    let now = ContinuousClock.now
    for copy in [copy, other].compactMap({ $0 }) where copy.outcome == nil {
      result.include(
        copy.rate, done: copy.done, size: copy.total,
        active: !copy.paused && !copy.stopping && copy.phase == .transferring, at: now)
    }
    for job in uploads.values {
      result.include(job.rate, done: job.done, size: job.total, at: now)
    }
    progress = result
  }

  private var summary: String {
    var fields = [String(format: L("%d transferências"), progress.count)]
    if let done = progress.completed, let total = progress.total {
      fields.append(
        ByteCountFormatter.string(fromByteCount: done, countStyle: .file) + " / "
          + ByteCountFormatter.string(fromByteCount: total, countStyle: .file))
    }
    if progress.bytesPerSecond > 0 {
      fields.append(
        ByteCountFormatter.string(
          fromByteCount: Int64(min(1e18, progress.bytesPerSecond)), countStyle: .file) + "/s")
    }
    if let eta = progress.remaining {
      fields.append(
        "≈ "
          + eta.formatted(
            .units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
      )
    }
    return fields.joined(separator: " · ")
  }

  var body: some View {
    if progress.count > 1 {
      Text(summary).font(.subheadline).monospacedDigit().fixedSize(
        horizontal: false, vertical: true)
    }
  }
}

struct RecoveryLocations: View {
  let names: WriteLocations
  private func line(_ title: String, _ path: String) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(title).font(.caption).foregroundStyle(.secondary)
      Text(verbatim: path).font(.callout.monospaced()).textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 9) {
      line(L("Destino"), names.path)
      if let backup = names.backup { line(L("Cópia anterior"), backup) }
      line(L("Envio temporário"), names.temporary)
      if let issuer = names.issuer { line(L("Código da conexão"), issuer) }
      if let reservation = names.reservation { line(L("Reserva"), reservation) }
      Text(
        L(
          "Esses nomes foram reservados para o envio e podem estar ausentes. Confira as versões no servidor. Não remova uma reserva enquanto outro Mac puder retomar a operação."
        )
      )
      .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
  }
}
