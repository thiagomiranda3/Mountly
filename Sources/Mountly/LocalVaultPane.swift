import AppKit
import MountCore
import SwiftUI

struct LocalVaultPane: View {
  @ObservedObject var model: Manager
  @Environment(\.dismiss) private var dismiss
  enum Operation { case create, verify, restore, s3 }
  @State var operation = Operation.create
  private var opening: Bool { operation != .create }
  @State var checkS3 = false
  @State private var remotePath = ""
  @State private var storedVault: VaultS3Selection?
  @State private var verification: LocalVault.Check?
  @State private var identify = false
  @State private var savedReference = ""
  @State private var compared = false
  private var validReference: Bool {
    savedReference.isEmpty || (try? VaultReference(savedReference)) != nil
  }
  @State private var destination: UUID?
  @State private var upload: S3VaultUpload?
  @State private var target: VaultS3Location?
  @State private var uploadSummary = ""
  @State private var selection: URL?
  @State private var file: LocalVault.Source?
  @State private var collection: LocalVault.Selection?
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
    opening || password.utf8.elementsEqual(confirmation.utf8)
  }

  private var ready: Bool {
    if operation == .verify && checkS3 {
      guard let destination, model.readableVaultStores.contains(where: { $0.id == destination }),
        let profile = model.bridges[destination]?.storage.profile
      else { return false }
      return (try? profile.vaultPrefix(remotePath)) != nil && !savedReference.isEmpty
        && validReference
    }
    return (operation != .s3 || model.writableVaultStores.contains { $0.id == destination })
      && selection != nil && !password.isEmpty && matches && validReference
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
      if let storedVault {
        remoteVerification(storedVault)
      } else if let target {
        publication(target)
      } else if let result {
        Divider()
        Label(resultTitle, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        Text(result.lastPathComponent).lineLimit(2).truncationMode(.middle).privacySensitive()
        if let verification {
          Text(Self.totals(verification)).font(.callout)
          note(L("O conteúdo conferiu com o recibo do cofre. Nenhum arquivo foi restaurado."))
        } else if operation == .verify && checkS3 {
          note(
            L(
              "Para abrir os arquivos, escolha Restaurar cofre e informe a senha. A pasta salva continua criptografada."
            ))
        } else if !opening {
          note(
            L(
              "Guarde a pasta inteira. Para restaurar, selecione a pasta e informe a mesma senha."
            ))
        }
        if compared {
          Label(L("A cópia corresponde ao identificador salvo."), systemImage: "checkmark.seal")
            .font(.callout)
        } else if let value = verification?.reference {
          VaultReferenceView(value: value)
        }
        HStack {
          Button(L("Mostrar no Finder")) {
            NSWorkspace.shared.activateFileViewerSelecting([result])
          }
          Spacer()
          Button(L("Concluir")) { dismiss() }.keyboardShortcut(.defaultAction)
        }
      } else {
        Picker(L("Operação"), selection: $operation) {
          Text(L("Criar cofre")).tag(Operation.create)
          Text(L("Conferir")).tag(Operation.verify)
          Text(L("Restaurar cofre")).tag(Operation.restore)
          Text(L("Enviar ao S3")).tag(Operation.s3)
        }.pickerStyle(.segmented).labelsHidden()
          .onChange(of: operation) { _, _ in
            checkS3 = false
            reset()
          }
          .disabled(job != nil)
        if operation == .verify {
          Picker(L("Local da cópia"), selection: $checkS3) {
            Text(L("Neste Mac")).tag(false)
            Text("S3").tag(true)
          }.pickerStyle(.segmented).disabled(job != nil)
            .onChange(of: checkS3) { _, _ in reset() }
        }
        if operation == .verify && checkS3 {
          VaultS3CheckForm(
            model: model, connection: $destination, location: $remotePath,
            reference: $savedReference
          )
          .disabled(job != nil)
          .onChange(of: destination) { _, _ in issue = "" }
          .onChange(of: remotePath) { _, _ in issue = "" }
          .onChange(of: savedReference) { _, _ in issue = "" }
        } else {
          content.disabled(job != nil)
        }
        status
        HStack {
          Button(job == nil ? L("Fechar") : L("Cancelar")) {
            if let job { job.cancel() } else { dismiss() }
          }.keyboardShortcut(.cancelAction)
          Spacer()
          Button(primaryAction) {
            submit()
          }
          .keyboardShortcut(.defaultAction).disabled(!ready || job != nil)
        }
      }
    }.padding(20).frame(width: 444, alignment: .leading).fixedSize(
      horizontal: false, vertical: true
    )
    .interactiveDismissDisabled(job != nil)
    .onChange(of: model.mounts) { _, _ in
      guard job == nil, result == nil, let destination else { return }
      if operation == .verify && checkS3 {
        guard storedVault?.complete != true else { return }
        if let store = model.bridges[destination]?.storage,
          model.readableVaultStores.contains(where: { $0.id == destination }),
          storedVault.map({ (try? $0.check.requireSource(store)) != nil }) ?? true
        {
          return
        }
        storedVault = nil
        self.destination = nil
        issue = L("A sessão mudou. Confira os dados antes de confirmar novamente.")
        return
      }
      guard operation == .s3 else { return }
      if let upload, let store = model.bridges[destination]?.storage,
        (try? upload.requireDestination(store)) != nil
      {
        return
      }
      if upload == nil, model.writableVaultStores.contains(where: { $0.id == destination }) {
        return
      }
      reset()
      issue = L("A sessão mudou. Confira os dados antes de confirmar novamente.")
    }
    .onDisappear {
      job?.cancel()
      reset()
    }
  }

  private func note(_ text: String) -> some View {
    Text(text).font(.callout).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
  }

  private var primaryAction: String {
    switch operation {
    case .s3: L("Conferir e revisar…")
    case .verify: checkS3 ? L("Consultar tamanho…") : L("Conferir conteúdo")
    case .create, .restore: L("Escolher destino…")
    }
  }

  private var resultTitle: String {
    switch operation {
    case .create: L("Cofre criado e conferido")
    case .verify: checkS3 ? L("Cofre salvo e conferido no Mac") : L("Cofre conferido")
    case .restore: L("Cópia restaurada e conferida")
    case .s3: L("Cofre enviado e conferido no S3")
    }
  }

  private static func totals(_ check: LocalVault.Check) -> String {
    var parts = [String]()
    if check.files > 0 {
      parts.append(
        check.files == 1 ? L("1 arquivo") : String(format: L("%d arquivos"), check.files))
    }
    if check.folders > 0 {
      parts.append(
        check.folders == 1 ? L("1 pasta") : String(format: L("%d pastas"), check.folders))
    }
    return parts.joined(separator: " · ")
  }

  private var selectionTitle: String {
    if let collection, collection.selectedCount > 1 {
      return String(format: L("%d itens selecionados"), collection.selectedCount)
    }
    return selection?.lastPathComponent
      ?? (opening ? L("Pasta do cofre") : L("Arquivos ou pastas"))
  }

  private static func summary(count: Int, bytes: Int64) -> String {
    let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    let label = count == 1 ? L("1 item") : String(format: L("%d itens"), count)
    return label + " · " + size
  }

  @ViewBuilder private var content: some View {
    HStack {
      VStack(alignment: .leading, spacing: 3) {
        Text(selectionTitle).lineLimit(1).truncationMode(.middle)
        if let collection {
          note(Self.summary(count: collection.count, bytes: collection.bytes))
        } else if let file {
          note(ByteCountFormatter.string(fromByteCount: file.bytes, countStyle: .file))
        }
      }
      Spacer()
      Button(L("Escolher…")) { choose() }
    }
    if operation == .s3 {
      let stores = model.writableVaultStores
      if stores.isEmpty {
        note(L("Monte uma conexão S3 de rede com permissão de escrita."))
      } else {
        Picker(L("Destino"), selection: $destination) {
          Text(L("Escolher conexão…")).tag(UUID?.none)
          ForEach(stores) { item in
            Text(verbatim: item.name).tag(Optional(item.id))
          }
        }.onChange(of: destination) { _, _ in issue = "" }
        note(L("Primeiro vamos conferir o cofre local. Você revisará o destino antes do envio."))
      }
    } else if operation == .verify {
      note(
        L(
          "Selecione a pasta do cofre. O Mountly lê e confere todos os arquivos sem gravar cópias descriptografadas no disco."
        ))
    } else if opening {
      note(
        L(
          "Selecione um cofre criado pelo Mountly. O conteúdo restaurado ficará legível no destino."
        ))
    } else {
      note(
        L(
          "O Mountly protege os nomes e o conteúdo em uma nova pasta. Inclui subpastas e arquivos ocultos. As etiquetas do Finder ficam nos originais."
        ))
    }
    if opening {
      VStack(alignment: .leading, spacing: 6) {
        TextField(L("Identificador salvo (opcional)"), text: $savedReference)
          .autocorrectionDisabled().privacySensitive()
          .onChange(of: savedReference) { _, _ in issue = "" }
        if !validReference {
          Text(L("Cole o identificador inteiro, incluindo MV1- no início.")).font(.callout)
            .foregroundStyle(.red)
        } else if operation == .verify && savedReference.isEmpty {
          Toggle(L("Gerar identificador desta cópia"), isOn: $identify)
          if identify {
            note(L("O cálculo faz uma leitura adicional dos arquivos criptografados."))
          }
        } else if !savedReference.isEmpty {
          note(L("Se a cópia for diferente, o Mountly vai interromper a operação."))
        }
      }
    }
    VStack(alignment: .leading, spacing: 8) {
      SecureField(L("Senha do cofre"), text: $password)
        .privacySensitive().onChange(of: password) { _, _ in issue = "" }
      if !opening {
        SecureField(L("Repita a senha"), text: $confirmation)
          .privacySensitive()
      }
      if !opening && !confirmation.isEmpty && !matches {
        Text(L("As senhas não coincidem.")).font(.callout).foregroundStyle(.red)
      } else if !password.isEmpty, let reason = passwordError {
        note(reason)
      } else if !opening {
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

  private func reset(keepingReference: Bool = false) {
    if !keepingReference {
      savedReference = ""
      identify = false
      destination = nil
    }
    storedVault = nil
    remotePath = ""
    upload = nil
    target = nil
    uploadSummary = ""
    result = nil
    compared = false
    verification = nil
    selection = nil
    file = nil
    collection = nil
    folder = nil
    password = ""
    confirmation = ""
    issue = ""
    incomplete = nil
  }

  private func pick(_ panel: NSSavePanel) async -> URL? {
    await withTaskCancellationHandler {
      if Task.isCancelled { return nil }
      guard await panel.begin() == .OK else { return nil }
      if let open = panel as? NSOpenPanel { return open.urls.first }
      return panel.url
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
      panel.canChooseDirectories = true
      panel.canChooseFiles = !opening
      panel.allowsMultipleSelection = !opening
      panel.resolvesAliases = false
      panel.message =
        opening ? L("Selecione a pasta do cofre.") : L("Até 256 itens de uma mesma pasta local.")
      guard let url = await pick(panel) else { return }
      reset(keepingReference: true)
      activity = L("Conferindo seleção…")
      if opening {
        folder = try await model.inspectCopyFolder(url)
      } else if panel.urls.count == 1 && !url.hasDirectoryPath {
        file = try await LocalVault.select(url)
      } else {
        collection = try await LocalVault.collect(panel.urls)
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

  @ViewBuilder private func publication(_ location: VaultS3Location) -> some View {
    Divider()
    Text(selectionTitle).lineLimit(1).truncationMode(.middle).privacySensitive()
    VaultS3Review(
      target: location, summary: uploadSummary, reference: verification?.reference,
      complete: result != nil)
    if let upload {
      if let job {
        if let copy = model.copies[upload.profileID], let meter = copy.reviewMeter {
          S3ReviewDetails(meter: meter)
        } else {
          status
        }
        HStack {
          Button(L("Cancelar")) { job.cancel() }.keyboardShortcut(.cancelAction)
          Spacer()
          if model.copies[upload.profileID]?.paused == true { Text(L("Pausado")) }
        }
      } else {
        status
        HStack {
          Button(L("Voltar")) {
            self.upload = nil
            target = nil
            verification = nil
            issue = ""
          }.keyboardShortcut(.cancelAction)
          Spacer()
          Button(L("Enviar cofre")) { publish(upload) }.buttonStyle(.borderedProminent)
        }
      }
    } else {
      HStack {
        if let result {
          Button(L("Mostrar no Finder")) {
            NSWorkspace.shared.activateFileViewerSelecting([result])
          }
        }
        Spacer()
        Button(L("Concluir")) { dismiss() }.keyboardShortcut(.defaultAction)
      }
    }
  }

  private func publish(_ plan: S3VaultUpload) {
    start { id in
      activity = L("Copiando e verificando no S3…")
      let control = DownloadControl()
      do {
        try await withTaskCancellationHandler {
          try await model.sendVault(plan, control: control)
        } onCancel: {
          control.cancel()
        }
        guard request == id else { return }
        result = plan.local
        upload = nil
        folder = nil
      } catch {
        guard request == id else { return }
        upload = nil
        target = nil
        verification = nil
        let reason =
          error is CancellationError ? L("Envio interrompido.") : error.localizedDescription
        issue =
          reason + " "
          + L("Antes de enviar de novo, confira o destino em Recuperação → Lotes do S3.")
      }
    }
  }

  @ViewBuilder private func remoteVerification(_ selection: VaultS3Selection) -> some View {
    Divider()
    VaultS3CheckReview(
      target: selection.target, summary: selection.summary, complete: selection.complete)
    if job != nil, let copy = model.copies[selection.check.profileID] {
      CopyProgress(model: model, job: copy)
    } else if let job {
      status
      Button(L("Cancelar")) { job.cancel() }.keyboardShortcut(.cancelAction)
    } else {
      status
      VaultS3CheckActions(complete: selection.complete) {
        if selection.complete {
          dismiss()
        } else {
          storedVault = nil
          issue = ""
        }
      } save: {
        verifyStored(selection, save: true)
      } verify: {
        verifyStored(selection, save: false)
      }
    }
  }

  private func verifyStored(_ selection: VaultS3Selection, save: Bool) {
    let plan = selection.check
    start { id in
      var target: URL?
      if save {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = plan.prefix
        panel.message =
          selection.summary + "\n"
          + L(
            "Escolha uma pasta nova. O Mountly vai baixar os dados criptografados e conferir a cópia antes de salvá-la."
          )
        guard let destination = await pick(panel), request == id else { return }
        target = destination
      }
      activity = save ? L("Salvando cofre no Mac…") : L("Conferindo cofre no S3…")
      let control = DownloadControl()
      do {
        try await withTaskCancellationHandler {
          try await model.verifyStoredVault(plan, savingTo: target, control: control)
        } onCancel: {
          control.cancel()
        }
        guard request == id else { return }
        if let target {
          reset()
          compared = true
          result = target
        } else {
          storedVault?.complete = true
        }
      } catch {
        guard request == id else { return }
        storedVault = nil
        if error is CancellationError {
          issue = save ? L("Cópia cancelada.") : L("Conferência cancelada.")
        } else {
          throw error
        }
      }
    }
  }

  private func submit() {
    if operation == .verify && checkS3 {
      guard ready, let destination else { return }
      start { id in
        activity = L("Consultando o tamanho do cofre…")
        let control = DownloadControl()
        let check = try await withTaskCancellationHandler {
          try await model.reviewStoredVault(
            destination, location: remotePath, reference: VaultReference(savedReference),
            control: control)
        } onCancel: {
          control.cancel()
        }
        guard request == id, let store = model.bridges[destination]?.storage else { return }
        try check.requireSource(store)
        storedVault = VaultS3Selection(
          check: check, target: VaultS3Location(store.profile, prefix: check.prefix))
      }
      return
    }
    guard ready, let selection else { return }
    start { id in
      let expected = savedReference.isEmpty ? nil : try VaultReference(savedReference)
      let secret = password
      password = ""
      confirmation = ""
      let progress: @Sendable (LocalVault.Phase) -> Void = { phase in
        Task { @MainActor in show(phase, for: id) }
      }
      let update: LocalVault.CollectionProgress = { phase, current, count in
        Task { @MainActor in
          guard request == id else { return }
          show(phase, for: id)
          if current < count && count > 1 {
            activity += " " + String(format: L("%d de %d"), current + 1, count)
          }
        }
      }
      let opened: LocalVault.Contents?
      if opening {
        guard let folder else { return }
        show(.preparing, for: id)
        let origin = operation == .s3 ? try model.vaultOrigin(destination) : nil
        let contents = try await LocalVault.contents(selection, in: folder, password: secret)
        if let origin {
          show(.checking, for: id)
          let store = origin.bridge.storage
          let approved = try await contents.reviewS3Vault(for: store, expecting: expected)
          try Task.checkCancellation()
          try origin.requireAvailable(model)
          try approved.requireDestination(store)
          guard request == id else { return }
          verification = approved.verified
          compared = expected != nil
          uploadSummary =
            Self.totals(approved.verified) + " · "
            + ByteCountFormatter.string(fromByteCount: approved.bytes, countStyle: .file)
          target = VaultS3Location(store.profile, prefix: approved.prefix)
          upload = approved
          return
        }
        if operation == .verify {
          show(.checking, for: id)
          let check = try await contents.verify(identify: identify, expecting: expected)
          try Task.checkCancellation()
          guard request == id else { return }
          reset()
          compared = expected != nil
          verification = check
          result = selection
          return
        }
        opened = contents
      } else {
        opened = nil
      }
      let panel = NSSavePanel()
      switch opened {
      case .file(let original):
        panel.nameFieldStringValue = original.name
        panel.message = L("Escolha um nome novo. O Mountly não substitui arquivos existentes.")
      case .collection(let archive):
        panel.nameFieldStringValue = L("Arquivos restaurados")
        panel.message =
          Self.summary(count: archive.count, bytes: archive.bytes)
          + " · " + L("Escolha um nome novo para a pasta de destino.")
      case nil:
        panel.nameFieldStringValue = L("Meu cofre")
        panel.message = L(
          "Escolha um nome novo para a pasta do cofre. Não use informações confidenciais no nome da pasta."
        )
      }
      activity = L("Aguardando escolha…")
      guard let target = await pick(panel) else { return }
      activity = L("Conferindo seleção…")
      let parent = try await LocalCopyFolder.inspect(
        target.deletingLastPathComponent(), freeName: target.lastPathComponent)
      if let opened {
        try await opened.restore(to: target, in: parent, expecting: expected, progress: update)
      } else if let collection {
        try await LocalVault.create(
          collection, password: secret, to: target, in: parent, progress: update)
      } else if let file {
        try await LocalVault.create(
          file, password: secret, to: target, in: parent, progress: progress)
      } else {
        return
      }
      reset()
      compared = expected != nil
      result = target
    }
  }
}
