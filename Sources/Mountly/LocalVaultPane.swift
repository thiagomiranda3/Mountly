import AppKit
import MountCore
import SwiftUI

struct LocalVaultPane: View {
  let model: Manager
  @Environment(\.dismiss) private var dismiss
  @State var restoring = false
  @State private var selection: URL?
  @State private var file: LocalVault.Source?
  @State private var folder: LocalCopyFolder?
  @State private var password = ""
  @State private var confirmation = ""
  @State private var activity = ""
  @State private var issue = ""
  @State private var result: URL?
  @State private var incomplete: URL?
  @State private var request: UUID?
  @State private var job: Task<Void, Never>?

  private var matches: Bool {
    restoring || password.utf8.elementsEqual(confirmation.utf8)
  }

  private var ready: Bool {
    selection != nil && !password.isEmpty && matches
      && (try? LocalVault.validate(password: password)) != nil
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack(spacing: 10) {
        Image(systemName: "lock.doc").font(.title).foregroundStyle(.tint)
        VStack(alignment: .leading, spacing: 3) {
          Text(L("Cofre local")).font(.headline)
          Text(L("Cópia criptografada com rclone crypt")).font(.callout)
            .foregroundStyle(.secondary)
        }
      }
      if let result {
        Divider()
        Label(
          restoring ? L("Arquivo restaurado e conferido") : L("Cofre criado e conferido"),
          systemImage: "checkmark.circle.fill"
        ).foregroundStyle(.green)
        Text(result.lastPathComponent).lineLimit(2).truncationMode(.middle)
        if !restoring {
          note(
            L(
              "Guarde os dois arquivos juntos. Para restaurar, selecione a pasta inteira e informe a mesma senha."
            ))
        }
        HStack {
          Button(L("Mostrar no Finder")) {
            NSWorkspace.shared.activateFileViewerSelecting([result])
          }
          Spacer()
          Button(L("Concluir")) { dismiss() }.keyboardShortcut(.defaultAction)
        }
      } else {
        Picker(L("Operação"), selection: $restoring) {
          Text(L("Criar cofre")).tag(false)
          Text(L("Restaurar arquivo")).tag(true)
        }.pickerStyle(.segmented).labelsHidden()
          .onChange(of: restoring) { _, _ in reset() }
          .disabled(job != nil)
        content.disabled(job != nil)
        status
        HStack {
          Button(job == nil ? L("Fechar") : L("Cancelar")) {
            if let job { job.cancel() } else { dismiss() }
          }.keyboardShortcut(.cancelAction)
          Spacer()
          Button(L("Escolher destino…")) { submit() }
            .keyboardShortcut(.defaultAction).disabled(!ready || job != nil)
        }
      }
    }.padding(20).frame(width: 444, alignment: .leading).fixedSize(
      horizontal: false, vertical: true
    )
    .interactiveDismissDisabled(job != nil)
    .onDisappear {
      job?.cancel()
      reset()
    }
  }

  private func note(_ text: String) -> some View {
    Text(text).font(.callout).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
  }

  @ViewBuilder private var content: some View {
    HStack {
      VStack(alignment: .leading, spacing: 3) {
        Text(
          selection?.lastPathComponent
            ?? (restoring ? L("Pasta do cofre") : L("Arquivo original"))
        )
        .lineLimit(1).truncationMode(.middle)
        if let file {
          note(ByteCountFormatter.string(fromByteCount: file.bytes, countStyle: .file))
        }
      }
      Spacer()
      Button(L("Escolher…")) { choose() }
    }
    if restoring {
      note(
        L(
          "Escolha um cofre criado pelo Mountly. O arquivo restaurado ficará legível na pasta de destino."
        ))
    } else {
      note(
        L(
          "Uma pasta nova guarda o conteúdo e o nome do arquivo, ambos criptografados. O original permanece no Mac. Etiquetas e outros atributos do Finder ficam no original."
        ))
    }
    VStack(alignment: .leading, spacing: 8) {
      SecureField(L("Senha do cofre"), text: $password)
        .privacySensitive().onChange(of: password) { _, _ in issue = "" }
      if !restoring {
        SecureField(L("Repita a senha"), text: $confirmation)
          .privacySensitive()
      }
      if !restoring && !confirmation.isEmpty && !matches {
        Text(L("As senhas não coincidem.")).font(.callout).foregroundStyle(.red)
      } else if !password.isEmpty, let reason = passwordError {
        note(reason)
      } else if !restoring {
        note(
          L(
            "Use 12 caracteres ou mais. Guarde a senha em um local seguro. O Mountly não consegue recuperá-la."
          ))
      }
    }
  }

  private var passwordError: String? {
    do {
      try LocalVault.validate(password: password)
      return nil
    } catch { return error.localizedDescription }
  }

  @ViewBuilder private var status: some View {
    if job != nil {
      HStack {
        ProgressView().controlSize(.small)
        Text(activity).font(.callout)
      }
    } else if !issue.isEmpty {
      Text(issue).font(.callout).foregroundStyle(.red)
        .fixedSize(horizontal: false, vertical: true)
      if let incomplete {
        Button(L("Mostrar pasta temporária no Finder")) {
          NSWorkspace.shared.activateFileViewerSelecting([incomplete])
        }
      }
    }
  }

  private func reset() {
    selection = nil
    file = nil
    folder = nil
    password = ""
    confirmation = ""
    issue = ""
    incomplete = nil
  }

  private func pick(_ panel: NSSavePanel) async -> URL? {
    await withTaskCancellationHandler {
      if Task.isCancelled { return nil }
      return await panel.selectedURL()
    } onCancel: {
      Task { @MainActor in panel.cancelPanel() }
    }
  }

  private func start(_ work: @escaping @MainActor (UUID) async throws -> Void) {
    guard job == nil else { return }
    issue = ""
    incomplete = nil
    guard let token = model.beginVaultOperation() else {
      issue = L("Aguarde a operação atual terminar.")
      return
    }
    request = token
    activity = L("Aguardando escolha…")
    job = Task { @MainActor in
      defer {
        request = nil
        job = nil
        model.finishVaultOperation(token)
      }
      do {
        try await work(token)
      } catch let partial as LocalVault.Incomplete {
        incomplete = partial.folder
        issue = partial.localizedDescription
      } catch is CancellationError {
      } catch {
        issue = error.localizedDescription
      }
    }
  }

  private func choose() {
    start { _ in
      let panel = NSOpenPanel()
      panel.canChooseDirectories = restoring
      panel.canChooseFiles = !restoring
      panel.allowsMultipleSelection = false
      panel.resolvesAliases = false
      panel.message = restoring ? L("Selecione a pasta do cofre.") : L("Selecione um arquivo.")
      guard let url = await pick(panel) else { return }
      reset()
      activity = L("Conferindo seleção…")
      if restoring {
        folder = try await LocalCopyFolder.inspect(url)
      } else {
        file = try await LocalVault.select(url)
      }
      try Task.checkCancellation()
      selection = url
    }
  }

  private func show(_ phase: LocalVault.Phase, for id: UUID) {
    guard id == request else { return }
    switch phase {
    case .preparing: activity = L("Preparando cofre…")
    case .reading: activity = L("Lendo o original…")
    case .encrypting: activity = L("Criptografando…")
    case .restoring: activity = L("Restaurando arquivo…")
    case .checking: activity = L("Conferindo conteúdo…")
    case .publishing: activity = L("Concluindo…")
    }
  }

  private func submit() {
    guard ready, let selection else { return }
    start { id in
      let secret = password
      password = ""
      confirmation = ""
      let progress: @Sendable (LocalVault.Phase) -> Void = { phase in
        Task { @MainActor in show(phase, for: id) }
      }
      let opened: LocalVault.Opened?
      if restoring, let folder {
        show(.preparing, for: id)
        opened = try await LocalVault.open(selection, in: folder, password: secret)
      } else {
        opened = nil
      }
      let panel = NSSavePanel()
      panel.nameFieldStringValue = opened?.name ?? L("Meu cofre")
      panel.message =
        restoring
        ? L("Escolha um nome novo. O Mountly não substitui arquivos existentes.")
        : L(
          "Escolha um nome novo para a pasta do cofre. Não use informações confidenciais no nome da pasta."
        )
      activity = L("Aguardando escolha…")
      guard let target = await pick(panel) else { return }
      activity = L("Conferindo seleção…")
      let parent = try await LocalCopyFolder.inspect(
        target.deletingLastPathComponent(), freeName: target.lastPathComponent)
      if let opened {
        try await opened.restore(to: target, in: parent, progress: progress)
      } else if let file {
        try await LocalVault.create(
          file, password: secret, to: target, in: parent, progress: progress)
      } else {
        return
      }
      reset()
      result = target
    }
  }
}
