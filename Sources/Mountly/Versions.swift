import AppKit
import Foundation
import MountCore
import SwiftUI

@MainActor final class Updates: ObservableObject {
  private enum Key {
    static let enabled = "automatic-stable-updates"
    static let lastAttempt = "last-stable-check"
    static let result = "last-update-result"
  }
  static let installed = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
  static let channel = Bundle.main.infoDictionary?["MountlyChannel"] as? String ?? ""
  static var label: String { installed + (channel.isEmpty ? "" : "-" + channel) }

  @Published private(set) var enabled = Manager.defaults.bool(forKey: Key.enabled)
  @Published private(set) var result = Manager.defaults.string(forKey: Key.result) ?? ""
  @Published private(set) var checking = false
  private var job: Task<Void, Never>?
  private var prepared: UpdateInstaller?
  private(set) var staging = false
  private var terminating = false

  // No timers, launch items or helper daemon. Checks are opt-in and run
  // only at launch (once per day), or on a deliberate click.
  func launch(_ model: Manager) {
    guard enabled else { return }
    let now = Date().timeIntervalSince1970
    let previous = Manager.defaults.double(forKey: Key.lastAttempt)
    guard now < previous || now - previous >= 24 * 3600 else { return }
    check(model, automatic: true)
  }

  func setEnabled(_ newValue: Bool, model: Manager) {
    enabled = newValue
    Manager.defaults.set(newValue, forKey: Key.enabled)
    if newValue {
      check(model, automatic: true)
    } else {
      job?.cancel()
      prepared?.discard()
      prepared = nil
      result = ""
      Manager.defaults.removeObject(forKey: Key.result)
    }
  }

  private func ready(_ model: Manager) -> Bool {
    guard !model.busy, model.mounts.isEmpty, model.bridges.isEmpty, model.serverJobs.isEmpty,
      model.secondaryCopies.isEmpty, model.pending.values.allSatisfy({ $0 == 0 }),
      UpdateInstaller.personalInstallation(Bundle.main.bundleURL),
      UpdateInstaller.journalsClear(Journal.root)
    else { return false }
    let running = NSRunningApplication.runningApplications(
      withBundleIdentifier: "io.github.thiagomiranda3.Mountly")
    return !running.contains(where: { $0.processIdentifier != getpid() })
  }

  func check(_ model: Manager, automatic: Bool) {
    guard !terminating, !checking, !automatic || enabled else { return }
    if automatic && !ready(model) {
      result = L("Atualização adiada. Confira os volumes, as transferências e as pendências.")
      return
    }
    if enabled {
      Manager.defaults.set(Date().timeIntervalSince1970, forKey: Key.lastAttempt)
    }
    checking = true
    result = ""
    job = Task {
      defer {
        staging = false
        checking = false
        job = nil
      }
      do {
        let found = try await ReleaseCatalog.check(automatic: automatic)
        try Task.checkCancellation()
        guard let offer = found else {
          result = L("Nenhuma versão estável publicada.")
          return
        }
        guard offer.version.newer(than: Self.installed, channel: Self.channel) else {
          result = L("Nenhuma versão estável mais recente.")
          return
        }
        result = L("Nova versão disponível · ") + offer.version.description
        guard enabled, !terminating else { return }
        guard let package = offer.package else {
          result += "\n" + L("Não há pacote imutável verificado para este Mac.")
          return
        }
        guard ready(model) else {
          result +=
            "\n" + L("Atualização adiada. Confira os volumes, as transferências e as pendências.")
          return
        }
        staging = true
        result = L("Baixando e conferindo a atualização…")
        let next = try await UpdateInstaller.prepare(package, target: Bundle.main.bundleURL)
        try Task.checkCancellation()
        guard enabled, !terminating else {
          next.discard()
          return
        }
        prepared?.discard()
        prepared = next
        result = L("Pronta para instalar ao sair · ") + offer.version.description
      } catch is CancellationError {
      } catch {
        if !Task.isCancelled { result = error.localizedDescription }
      }
    }
  }

  /// Wait for the read-only image to detach before allowing a quit during
  /// staging. A user quit never waits for a new update to download.
  func cancelStaging() async {
    terminating = true
    job?.cancel()
    await job?.value
    terminating = false
  }

  func finish(_ model: Manager) {
    terminating = true
    job?.cancel()
    guard let prepared else { return }
    defer {
      prepared.discard()
      self.prepared = nil
    }
    guard enabled, ready(model) else {
      Manager.defaults.removeObject(forKey: Key.lastAttempt)
      return
    }
    do {
      try prepared.commit()
      Manager.defaults.set(L("Atualização concluída na última saída."), forKey: Key.result)
    } catch {
      Manager.defaults.set(error.localizedDescription, forKey: Key.result)
      Manager.defaults.removeObject(forKey: Key.lastAttempt)
    }
  }
}

struct Versions: View {
  @ObservedObject var model: Manager
  @ObservedObject var updates: Updates
  static var label: String { Updates.label }
  var body: some View {
    Section(L("Atualizações")) {
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text("Mountly " + Self.label)
          if let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String {
            Text(L("Compilação") + " " + build).font(.caption).foregroundStyle(.secondary)
          }
        }
        Spacer()
        Button(updates.checking ? L("Consultando…") : L("Verificar atualizações")) {
          updates.check(model, automatic: false)
        }.disabled(updates.checking)
      }
      Toggle(
        L("Instalar versões estáveis ao sair"),
        isOn: Binding(
          get: { updates.enabled }, set: { updates.setEnabled($0, model: model) })
      )
      .disabled(!UpdateInstaller.personalInstallation(Bundle.main.bundleURL))
      Text(
        L(
          "Para o Mountly em ~/Applications. Ao abrir, consulta o GitHub até uma vez por dia. Instala ao sair sem volumes nem envios pendentes. Desative para descartar a atualização preparada."
        )
      )
      .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      if !updates.result.isEmpty { Text(updates.result).foregroundStyle(.secondary) }
      Link(
        L("Ver versões no GitHub"),
        destination: URL(string: "https://github.com/thiagomiranda3/Mountly/releases")!)
    }
  }
}
