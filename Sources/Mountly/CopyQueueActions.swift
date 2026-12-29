import Foundation
import MountCore

/// Only the current head of an explicitly started queue can launch a
/// transfer. The ticket stays visible and movable during the disk read.
extension Manager {
  func startAdditions(_ review: ReviewedAdditions) async throws {
    let selection = review.selection
    let storage = selection.storage
    let id = storage.profile.id
    guard bridges[id]?.storage === storage, mounts[id] != nil else {
      throw Failure(L("A pasta mudou. Atualize a comparação."), 412)
    }
    let origin = try CopyOrigin(self, id: id)
    try origin.requireAvailable(self)
    let folder = try await inspectCopyFolder(selection.target)
    try origin.requireAvailable(self)
    try selection.checkDestination(folder)
    let display = L("Copiar itens novos") + " · " + String(selection.count)
    runCopy(storage, dest: selection.target, display: display, indicators: selection.indicators) {
      control, progress in
      try await review.copy(control: control, progress: progress)
    }
  }

  func enqueue(_ ticket: QueuedAdditions) async throws {
    guard let storage = bridges[ticket.volume]?.storage, ticket.matches(storage),
      mounts[ticket.volume] != nil
    else { throw Failure(L("A pasta mudou. Atualize a comparação."), 412) }
    let origin = try CopyOrigin(self, id: ticket.volume)
    let folder = try await inspectCopyFolder(ticket.target)
    try origin.requireMounted(self)
    try ticket.checkDestination(folder, using: storage)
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

  func queueSelectionChanged() {
    guard let check = queueInspection, copyQueue.next?.id != check.ticket else { return }
    queueInspection = nil
    check.task.cancel()
    if copyQueue.next != nil {
      Task { [weak self] in self?.advanceCopyQueue() }
    }
  }

  func advanceCopyQueue() {
    guard queueInspection == nil, let ticket = copyQueue.next else { return }
    let id = ticket.volume
    guard let origin = try? CopyOrigin(self, id: id), ticket.matches(origin.bridge.storage) else {
      dropQueuedCopies(id)
      return
    }
    do {
      try origin.requireAvailable(self)
    } catch {
      copyQueue.pause()
      alert = L("Fila pausada.") + " " + error.localizedDescription
      return
    }
    let storage = origin.bridge.storage
    let task = Task {
      do {
        let folder = try await inspectCopyFolder(ticket.target)
        try origin.requireAvailable(self)
        try ticket.checkDestination(folder, using: storage)
      } catch {
        // A pause, removal or reorder cancelled this query. Even a late
        // filesystem error must not pause or clear a newer run of the queue.
        guard !Task.isCancelled, copyQueue.next?.id == ticket.id else { return }
        queueInspection = nil
        guard bridges[id]?.storage === storage, ticket.matches(storage) else {
          dropQueuedCopies(id)
          return
        }
        copyQueue.pause()
        alert = L("Fila pausada.") + " " + error.localizedDescription
        return
      }
      guard !Task.isCancelled, copyQueue.next?.id == ticket.id else { return }
      queueInspection = nil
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
      #if DEBUG
        if let control = copies[id]?.control { queuedCopyStarted?(ticket.id, control) }
      #endif
    }
    queueInspection = (ticket.id, task)
  }

  private func setQueueIndicators(_ ticket: UUID, volume: UUID, paths: [String]) {
    guard copyQueue.active?.id == ticket else { return }
    copies[volume]?.indicatorPaths = paths
  }
}
