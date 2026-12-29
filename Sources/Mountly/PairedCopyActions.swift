import AppKit
import MountCore

extension Manager {
  func choosePair(_ id: UUID, path: String, entry: Entry) {
    guard let storage = bridges[id]?.storage, storage.profile.kind.web, entry.versioned,
      !entry.directory, copies[id] == nil, working[id] == nil
    else { return }
    let generation = storage.sessionGeneration
    var destinations = [CopyDestination]()
    do {
      for i in 1...2 {
        let picker = NSSavePanel()
        picker.nameFieldStringValue = path.remoteName ?? "Copy"
        picker.message =
          "\(i) / 2 · " + L("Escolha um nome livre. Cada cópia será verificada separadamente.")
        guard picker.runModal() == .OK, let file = picker.url else { return }
        try validateCopyDestination(file)
        guard !FileManager.default.fileExists(atPath: file.path) else {
          throw Failure(L("Escolha um nome novo para a cópia."))
        }
        destinations.append(CopyDestination(file))
      }
      guard storage === bridges[id]?.storage, copies[id] == nil, working[id] == nil else { return }
      guard generation == storage.sessionGeneration else {
        throw Failure(L("A sessão mudou. Reinicie a leitura para conferir a versão do arquivo."))
      }
      startPair(storage, path: path, entry: entry, destinations: destinations)
    } catch { alert = error.localizedDescription }
  }
  func startPair(_ storage: Storage, path: String, entry: Entry, destinations: [CopyDestination]) {
    let id = storage.profile.id
    guard destinations.count == 2, copies[id] == nil, working[id] == nil,
      bridges[id]?.storage === storage
    else { return }
    func job(_ index: Int) -> CopyJob {
      let dest = destinations[index]
      return CopyJob(
        id: id, path: "\(index + 1) · " + dest.url.path, control: dest.control,
        total: entry.size, indicatorPaths: [path])
    }
    copies[id] = job(0)
    secondaryCopies[id] = job(1)
    let updates = destinations.enumerated().map { index, value in
      copyUpdates(id, control: value.control, secondary: index == 1)
    }
    Task {
      defer {
        for report in updates { report.finish() }
        if secondaryCopies[id]?.control === destinations[1].control { secondaryCopies[id] = nil }
        if copies[id]?.control === destinations[0].control { copies[id] = nil }
      }
      do {
        let outcomes = try await storage.downloadPair(
          path, entry: entry, first: destinations[0], second: destinations[1]
        ) { index, done, total in
          updates[index].report(done, total)
        } completed: { [self] index, result in
          await MainActor.run {
            updates[index].finish()
            if index == 0, copies[id]?.control === destinations[index].control {
              copies[id]?.outcome = result
            } else if index == 1, secondaryCopies[id]?.control === destinations[index].control {
              secondaryCopies[id]?.outcome = result
            }
          }
        }
        var failures = [String]()
        for (i, result) in outcomes.enumerated() {
          let name = "\(i + 1) · " + destinations[i].url.lastPathComponent
          switch result {
          case .saved: remember(L("Cópia verificada e salva · ") + name)
          case .cancelled: remember(L("Cópia cancelada · ") + name)
          case .failed(let message):
            remember(L("Falha na cópia · ") + name)
            failures.append(name + " · " + message)
          }
        }
        if !failures.isEmpty { alert = failures.joined(separator: "\n") }
      } catch { alert = error.localizedDescription }
    }
  }
}
