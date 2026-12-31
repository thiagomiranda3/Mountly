import MountCore
import SwiftUI

extension Manager {
  var readableVaultStores: [Summary] {
    profiles.filter { item in
      item.kind == .s3 && mounts[item.id] != nil
        && bridges[item.id]?.storage.profile.canCheckS3Vault == true
    }
  }

  private func vaultReader(_ id: UUID) throws -> CopyOrigin {
    guard readableVaultStores.contains(where: { $0.id == id }) else {
      throw Failure(L("Monte uma conexão S3 de rede. O acesso de leitura é suficiente."))
    }
    let origin = try CopyOrigin(self, id: id)
    try origin.requireAvailable(self)
    return origin
  }

  func reviewStoredVault(
    _ id: UUID, location: String, reference: VaultReference, control: DownloadControl
  ) async throws -> S3VaultCheck {
    let origin = try vaultReader(id)
    let storage = origin.bridge.storage
    let phase = L("Consultando o tamanho do cofre…")
    working[id] = phase
    defer { if working[id] == phase { working[id] = nil } }
    let plan = try await S3VaultCheck.review(
      on: storage, location: location, expecting: reference, control: control)
    try origin.requireAvailable(self, working: phase)
    try plan.requireSource(storage)
    try control.checkCancelled()
    return plan
  }

  func verifyStoredVault(
    _ plan: S3VaultCheck, savingTo target: URL? = nil, control: DownloadControl
  ) async throws {
    let id = plan.profileID
    let origin = try vaultReader(id)
    let storage = origin.bridge.storage
    try plan.requireSource(storage)
    try control.checkCancelled()
    let folder: LocalCopyFolder?
    if let target {
      folder = try await validateCopyDestination(target, freeName: true)
      try origin.requireAvailable(self)
      try plan.requireSource(storage)
      try control.checkCancelled()
    } else {
      folder = nil
    }
    let phase = target == nil ? L("Conferindo cofre no S3…") : L("Salvando cofre no Mac…")
    working[id] = phase
    copies[id] = CopyJob(
      id: id, path: target == nil ? L("Conferir cofre no S3") : L("Salvar cofre no Mac"),
      control: control,
      total: plan.bytes, indicatorPaths: [plan.prefix])
    let updates = copyUpdates(id, control: control)
    defer {
      updates.finish()
      if copies[id]?.control === control {
        copies[id] = nil
        working[id] = nil
      }
    }
    if let target, let folder {
      try await plan.save(
        on: storage, to: target, in: folder, control: control, observe: updates.report)
      // The exclusive rename has already committed the new local folder.
      remember(L("Cofre salvo e conferido no Mac") + " · " + storage.profile.name)
      return
    }
    try await plan.verify(on: storage, control: control, observe: updates.report)
    try origin.requireAvailable(self, working: phase, control: control)
    try plan.requireSource(storage)
    remember(L("Cofre conferido no S3") + " · " + storage.profile.name)
  }
}

struct VaultS3CheckForm: View {
  @ObservedObject var model: Manager
  @Binding var connection: UUID?
  @Binding var location: String
  @Binding var reference: String

  var body: some View {
    let stores = model.readableVaultStores
    if stores.isEmpty {
      Text(L("Monte uma conexão S3 de rede. O acesso de leitura é suficiente."))
        .font(.callout).foregroundStyle(.secondary)
    } else {
      Picker(L("Conexão"), selection: $connection) {
        Text(L("Escolher conexão…")).tag(UUID?.none)
        ForEach(stores) { item in
          Text(verbatim: item.name).tag(Optional(item.id))
        }
      }
      VStack(alignment: .leading, spacing: 6) {
        Text(L("Pasta do cofre no S3")).font(.callout)
        TextField(L("Mountly-… ou s3://…"), text: $location)
          .autocorrectionDisabled().privacySensitive()
        if let connection, let profile = model.bridges[connection]?.storage.profile,
          !location.isEmpty, (try? profile.vaultPrefix(location)) == nil
        {
          Text(L("Use o nome Mountly-… ou o caminho s3:// da cópia nessa conexão."))
            .font(.callout).foregroundStyle(.red)
        }
      }
      VStack(alignment: .leading, spacing: 6) {
        Text(L("Identificador salvo")).font(.callout)
        TextField("MV1-…", text: $reference).autocorrectionDisabled().privacySensitive()
        if !reference.isEmpty, (try? VaultReference(reference)) == nil {
          Text(L("Cole o identificador inteiro, incluindo MV1- no início."))
            .font(.callout).foregroundStyle(.red)
        }
      }
      Text(
        L(
          "Confira a cópia criptografada sem senha. Primeiro vamos consultar o tamanho, sem baixar os arquivos."
        )
      )
      .font(.callout).foregroundStyle(.secondary)
    }
  }
}

struct VaultS3Selection {
  let check: S3VaultCheck
  let target: VaultS3Location
  var complete = false

  var summary: String {
    let count = String(format: L("%d objetos"), check.count)
    return count + " · " + ByteCountFormatter.string(fromByteCount: check.bytes, countStyle: .file)
  }
}

struct VaultS3CheckReview: View {
  let target: VaultS3Location
  let summary: String
  var complete = false

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Label(
        complete ? L("Cofre conferido no S3") : L("Conferir cofre no S3"),
        systemImage: complete ? "checkmark.seal.fill" : "externaldrive.badge.checkmark"
      )
      .font(.headline).foregroundStyle(complete ? Color.green : Color.primary)
      Text(summary).font(.callout)
      VaultS3Address(target: target)
      Text(
        complete
          ? L(
            "A cópia corresponde ao identificador salvo. Salvar no Mac exige um novo download."
          )
          : L(
            "As duas opções leem o cofre inteiro e podem gerar custos de transferência. Salvar no Mac também guarda uma cópia criptografada e verificada em uma pasta nova."
          )
      )
      .font(.callout).foregroundStyle(.secondary)
    }.fixedSize(horizontal: false, vertical: true)
  }
}

struct VaultS3CheckActions: View {
  let complete: Bool
  let back: () -> Void
  let save: () -> Void
  let verify: () -> Void

  var body: some View {
    HStack {
      if !complete {
        Button(L("Voltar"), action: back).keyboardShortcut(.cancelAction)
      }
      Spacer()
      Button(L("Salvar no Mac…"), action: save)
      if complete {
        Button(L("Concluir"), action: back).keyboardShortcut(.defaultAction)
      } else {
        Button(L("Conferir conteúdo"), action: verify).buttonStyle(.borderedProminent)
      }
    }
  }
}
