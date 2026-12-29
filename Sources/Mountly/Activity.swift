import MountCore
import SwiftUI

struct CopyJob: Identifiable {
  let id: UUID, path: String, control: DownloadControl
  var done: Int64 = 0, total: Int64 = 0
  var lastRefresh = ContinuousClock.now
  var paused = false, stopping = false
  var outcome: CopyResult?
  var reviewMeter: S3ReviewMeter?
  var indicatorPaths = [String]()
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
  func choosePath(_ id: UUID) throws -> String? {
    guard let base = mounts[id] else { throw Failure(L("Monte o volume primeiro.")) }
    let picker = NSOpenPanel()
    picker.directoryURL = base
    picker.message = L("Escolha um arquivo neste volume.")
    guard picker.runModal() == .OK, let url = picker.url else { return nil }
    let prefix = base.resolvingSymlinksInPath().standardizedFileURL.pathComponents
    let all = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
    guard all.starts(with: prefix), all.count > prefix.count else {
      throw Failure(L("Escolha um arquivo do volume selecionado."))
    }
    return all.dropFirst(prefix.count).joined(separator: "/")
  }
  func presign(_ summary: Summary, source: String? = nil) {
    let id = summary.id
    do {
      guard summary.kind == .s3, let path = try source ?? choosePath(id), working[id] == nil else {
        return
      }
      let dialog = NSAlert()
      dialog.messageText = L("Copiar link temporário do S3?")
      dialog.informativeText =
        L(
          "Quem tiver o link poderá baixar o arquivo por até 15 minutos. O link ficará na área de transferência. Requer AWS CLI."
        )
      dialog.addButton(withTitle: L("Copiar link"))
      dialog.addButton(withTitle: L("Cancelar"))
      guard dialog.runModal() == .alertFirstButtonReturn, working[id] == nil else { return }
      let account = try account(for: summary)
      working[id] = L("Gerando link…")
      Task {
        defer { working[id] = nil }
        do {
          let storage = try bridges[id]?.storage ?? Storage(account)
          let realPath = source != nil ? path : try await bridges[id]?.remotePath(path) ?? path
          let link = try await account.link(storage.filePath(realPath))
          NSPasteboard.general.clearContents()
          guard NSPasteboard.general.setString(link.absoluteString, forType: .string) else {
            throw Failure(L("Não foi possível copiar o link."))
          }
          remember(L("Link temporário copiado"))
        } catch { alert = error.localizedDescription }
      }
    } catch { alert = error.localizedDescription }
  }
  func validateCopyDestination(_ dest: URL) throws {
    try validateCopyFolder(dest.deletingLastPathComponent())
  }

  func validateCopyFolder(_ folder: URL) throws {
    let props = try folder.resolvingSymlinksInPath()
      .resourceValues(forKeys: [.volumeIsLocalKey, .volumeURLKey])
    guard props.volumeIsLocal == true, let volume = props.volume else {
      throw Failure(L("Escolha um disco local para a cópia."))
    }
    guard
      !mounts.values.contains(where: {
        $0.standardizedFileURL.path == volume.standardizedFileURL.path
      })
    else { throw Failure(L("Escolha uma pasta fora dos volumes do Mountly.")) }
  }
  func copyOffline(
    _ id: UUID, source: String? = nil, version: S3Revision? = nil, folder: Bool = false,
    selection: [String: Bool]? = nil
  ) {
    do {
      guard let storage = bridges[id]?.storage, copies[id] == nil,
        let path = try source ?? choosePath(id)
      else { return }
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
        save.message += " " + L("A cópia e os arquivos temporários no destino ficarão sem criptografia.")
      }
      guard save.runModal() == .OK, let dest = save.url else { return }
      try validateCopyDestination(dest)
      guard bridges[id]?.storage === storage, working[id] == nil, copies[id] == nil else { return }
      startCopy(
        storage, path: path, dest: dest, fromPicker: source == nil, version: version,
        folder: folder, selection: selection
      )
    } catch { alert = error.localizedDescription }
  }
  func startCopy(
    _ storage: Storage, path: String, dest: URL, fromPicker: Bool = false,
    version: S3Revision? = nil, folder: Bool = false, selection: [String: Bool]? = nil
  ) {
    let id = storage.profile.id
    let display = selection.map { L("Seleção do Finder") + " · " + String($0.count) } ?? path
    let indicators = selection.map { $0.keys.map { path.appendingRemote($0) } }
      ?? (version == nil && !fromPicker ? [path] : [])
    runCopy(storage, dest: dest, display: display, indicators: indicators) { [self] control, report in
      let realPath = fromPicker ? try await bridges[id]?.remotePath(path) ?? path : path
      if fromPicker, version == nil { copies[id]?.indicatorPaths = [realPath] }
      if folder {
        try await storage.downloadFolder(
          realPath, to: dest, control: control, selection: selection, progress: report)
      } else {
        try await storage.download(
          realPath, to: dest, control: control, verifiedCopy: true, version: version,
          progress: report)
      }
    }
  }

  func startAdditions(_ review: ReviewedAdditions) throws {
    let selection = review.selection
    let storage = selection.storage
    let id = storage.profile.id
    guard bridges[id]?.storage === storage, mounts[id] != nil else {
      throw Failure(L("A pasta mudou. Atualize a comparação."), 412)
    }
    guard working[id] == nil, copies[id] == nil, secondaryCopies[id] == nil, transfers[id] == nil
    else { throw Failure(L("Volume ocupado.")) }
    try validateCopyFolder(selection.target)
    let display = L("Copiar itens novos") + " · " + String(selection.count)
    runCopy(storage, dest: selection.target, display: display, indicators: selection.indicators) {
      control, progress in
      try await review.copy(control: control, progress: progress)
    }
  }

  func enqueue(_ ticket: QueuedAdditions) throws {
    guard let storage = bridges[ticket.volume]?.storage, ticket.matches(storage),
      mounts[ticket.volume] != nil
    else {
      throw Failure(L("A pasta mudou. Atualize a comparação."), 412)
    }
    try validateCopyFolder(ticket.target)
    try copyQueue.append(ticket)
    remember(L("Adicionado à fila") + " · " + ticket.name)
  }

  func startCopyQueue() {
    copyQueue.start()
    advanceCopyQueue()
  }

  func dropQueuedCopies(_ volume: UUID? = nil) {
    guard !copyQueue.isEmpty else { return }
    if copyQueue.invalidate(volume) > 0 {
      remember(L("A sessão mudou. Revise as cópias removidas da fila."))
    }
  }

  private func advanceCopyQueue() {
    guard let ticket = copyQueue.next else { return }
    let id = ticket.volume
    guard let storage = bridges[id]?.storage, mounts[id] != nil, ticket.matches(storage) else {
      dropQueuedCopies(id)
      return
    }
    do {
      guard working[id] == nil, copies[id] == nil, secondaryCopies[id] == nil,
        transfers[id] == nil
      else { throw Failure(L("Volume ocupado.")) }
      try validateCopyFolder(ticket.target)
    } catch {
      copyQueue.pause()
      alert = L("Fila pausada.") + " " + error.localizedDescription
      return
    }
    guard copyQueue.claim(ticket.id) else { return }
    let display = L("Copiar itens novos") + " · " + String(ticket.files + ticket.folders)
    runCopy(storage, dest: ticket.target, display: display, indicators: [], queued: ticket.id) {
      [self] control, progress in
      try await ticket.copy(
        using: storage, control: control,
        ready: { [weak self] paths in
          await self?.setQueueIndicators(ticket.id, volume: id, paths: paths)
        }, progress: progress)
    }
  }

  private func setQueueIndicators(_ ticket: UUID, volume: UUID, paths: [String]) {
    guard copyQueue.active?.id == ticket else { return }
    copies[volume]?.indicatorPaths = paths
  }

  func savePrevious(_ record: PendingUpload, id: UUID) {
    guard let storage = bridges[id]?.storage, copies[id] == nil, transfers[id] == nil,
      working[id] == nil, record.canSavePrevious(using: storage.profile)
    else { return }
    let save = NSSavePanel()
    save.directoryURL = URL.downloadsDirectory
    save.nameFieldStringValue = L("Anterior") + " - " + (record.path as NSString).lastPathComponent
    save.message = L(
      "Escolha um nome novo. O Mountly vai conferir a cópia do servidor com o SHA-256 registrado antes do envio. A pendência e o servidor ficarão intactos."
    )
    guard save.runModal() == .OK, let dest = save.url, bridges[id]?.storage === storage,
      copies[id] == nil, transfers[id] == nil, working[id] == nil
    else { return }
    do {
      try validateCopyDestination(dest)
      startPreviousCopy(storage, record: record, dest: dest)
    } catch { alert = error.localizedDescription }
  }

  func startPreviousCopy(_ storage: Storage, record: PendingUpload, dest: URL) {
    let display = L("Cópia anterior") + " · " + record.path
    runCopy(storage, dest: dest, display: display, indicators: []) { control, report in
      try await record.savePrevious(
        using: storage, to: dest, control: control, progress: report)
    }
  }

  private typealias CopyProgress = @Sendable (Int64, Int64) async -> Void
  private func runCopy(
    _ storage: Storage, dest: URL, display: String, indicators: [String], queued: UUID? = nil,
    perform: @escaping @MainActor (DownloadControl, @escaping CopyProgress) async throws -> Void
  ) {
    let id = storage.profile.id
    guard copies[id] == nil else { return }
    let control = DownloadControl()
    let receipt = storage.profile.kind == .crypt ? storage.profile.name : dest.lastPathComponent
    copies[id] = CopyJob(id: id, path: display, control: control, indicatorPaths: indicators)
    let updates = copyUpdates(id, control: control)
    Task {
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
  }
  func prepareOffline(_ session: EditSession, id: UUID, selection: Set<String>? = nil) {
    guard bridges[id]?.edits === session, working[id] == nil, copies[id] == nil else { return }
    let control = DownloadControl()
    let name = bridges[id]?.storage.profile.name ?? ""
    copies[id] = CopyJob(id: id, path: L("Uso offline") + " · " + name, control: control,
      indicatorPaths: Array((selection ?? []).prefix(256)))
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
  func copyUpdates(_ id: UUID, control: DownloadControl, secondary: Bool = false) -> CopyUpdates {
    CopyUpdates { [weak self, weak control] done, total in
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
    if !job.paused { job.rate.observe(done) }
    if secondary { secondaryCopies[id] = job } else { copies[id] = job }
  }
  func recover(_ record: PendingUpload, id: UUID) {
    guard let storage = bridges[id]?.storage, storage.profile.canWrite,
      transfers[id] == nil, working[id] == nil, record.matches(storage.profile)
    else { return }
    let dialog = NSAlert()
    dialog.messageText = L("Enviar como uma nova cópia?")
    dialog.informativeText =
      L(
        "A versão original e a pendência serão preservadas. Confira o novo arquivo antes de remover a pendência."
      )
    dialog.addButton(withTitle: L("Enviar cópia"))
    dialog.addButton(withTitle: L("Cancelar"))
    guard dialog.runModal() == .alertFirstButtonReturn, transfers[id] == nil, working[id] == nil
    else { return }
    working[id] = L("Recuperando…")
    Task {
      defer { working[id] = nil }
      do {
        let path = try await record.recover(using: storage)
        remember(L("Recuperado · ") + path)
      } catch { alert = error.localizedDescription }
    }
  }
  func discard(_ record: PendingUpload, id: UUID) {
    let dialog = NSAlert()
    dialog.messageText = L("Mover esta pendência para o Lixo?")
    dialog.informativeText = L("Verifique se você já salvou o conteúdo de ") + record.path + "."
    dialog.addButton(withTitle: L("Cancelar"))
    dialog.addButton(withTitle: L("Mover para o Lixo"))
    guard dialog.runModal() == .alertSecondButtonReturn, transfers[id] == nil, working[id] == nil,
      copies[id] == nil
    else { return }
    do {
      guard try Journal.pending(id).contains(record.id),
        try PendingUpload(folder: record.id) == record else {
        throw Failure(L("A pendência mudou. Confira os dados novamente."))
      }
      try FileManager.default.trashItem(at: record.id, resultingItemURL: nil)
      refreshPending(id)
    } catch { alert = error.localizedDescription }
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
      } else {
        ProgressView(value: Double(job.done), total: Double(max(1, job.total)))
        Text(
          ByteCountFormatter.string(fromByteCount: job.done, countStyle: .file) + " / "
            + ByteCountFormatter.string(fromByteCount: job.total, countStyle: .file)
        ).font(.caption).foregroundStyle(.secondary)
        if job.outcome == nil && !job.paused && !job.stopping {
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
        active: !copy.paused && !copy.stopping, at: now)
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
