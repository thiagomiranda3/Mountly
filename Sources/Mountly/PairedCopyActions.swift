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
        picker.nameFieldStringValue = String(path.split(separator: "/").last ?? "Copy")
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
    Task {
      defer {
        secondaryCopies[id] = nil
        copies[id] = nil
      }
      do {
        let outcomes = try await storage.downloadPair(
          path, entry: entry, first: destinations[0], second: destinations[1]
        ) { [self] index, done, total in
          await updateCopy(id, done, total, secondary: index == 1)
        } completed: { [self] index, result in
          await MainActor.run {
            if index == 0 {
              copies[id]?.outcome = result
            } else {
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
