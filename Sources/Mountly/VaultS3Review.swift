import AppKit
import MountCore
import SwiftUI

/// Freeze the exact destination the user approved. Never reconstruct the
/// success message from a profile that may have been edited in the meantime.
struct VaultS3Location: Equatable {
  let name: String
  let address: String
  let path: String

  init(_ profile: Profile, prefix: String) {
    name = profile.name
    address = profile.endpoint + (profile.port == 443 ? "" : ":\(profile.port)")
    path = profile.vaultAddress(prefix)
  }
}

/// Generated hyphens can look like part of an object key. Wrap the
/// selectable, unmodified string at character boundaries instead.
private struct VaultPathLabel: NSViewRepresentable {
  let value: String

  func makeNSView(context: Context) -> NSTextField {
    let field = NSTextField(wrappingLabelWithString: value)
    field.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
    field.lineBreakMode = .byCharWrapping
    field.maximumNumberOfLines = 0
    field.isSelectable = true
    field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return field
  }

  func updateNSView(_ field: NSTextField, context: Context) {
    if !field.stringValue.utf8.elementsEqual(value.utf8) { field.stringValue = value }
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView field: NSTextField, context: Context)
    -> CGSize?
  {
    guard let width = proposal.width, width.isFinite, width > 0, let cell = field.cell else {
      return nil
    }
    let bounds = NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)
    return CGSize(width: width, height: ceil(cell.cellSize(forBounds: bounds).height))
  }
}

struct VaultS3Address: View {
  let target: VaultS3Location

  private var address: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(verbatim: target.name).fontWeight(.medium)
      VaultPathLabel(value: target.address)
      VaultPathLabel(value: target.path)
    }.frame(maxWidth: .infinity, alignment: .leading)
  }

  var body: some View {
    ViewThatFits(in: .vertical) {
      address.fixedSize(horizontal: false, vertical: true)
      ScrollView { address }
    }
    .frame(maxWidth: .infinity, maxHeight: 140, alignment: .leading)
    .padding(10).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    .textSelection(.enabled).privacySensitive()
  }
}

struct VaultS3Review: View {
  let target: VaultS3Location
  let summary: String
  let reference: VaultReference?
  var complete = false

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Label(
        complete ? L("Cofre enviado e conferido no S3") : L("Nova pasta no S3"),
        systemImage: complete ? "checkmark.circle.fill" : "externaldrive.badge.plus"
      ).font(.headline).foregroundStyle(complete ? Color.green : Color.primary)
      Text(summary).font(.callout)
      VaultS3Address(target: target)
      Text(
        complete
          ? L("Mantenha o cofre local e a senha. Para restaurar, baixe a pasta inteira.")
          : L(
            "Serão enviados somente dados criptografados. Se o envio parar, alguns itens podem ficar no S3. A pasta local será mantida."
          )
      ).font(.callout).foregroundStyle(.secondary)
      if let reference { VaultReferenceView(value: reference) }
    }.fixedSize(horizontal: false, vertical: true)
  }
}

extension Manager {
  var writableVaultStores: [Summary] {
    profiles.filter { item in
      item.kind == .s3 && mounts[item.id] != nil
        && bridges[item.id]?.storage.profile.acceptsS3Vault == true
    }
  }

  func vaultOrigin(_ id: UUID?) throws -> CopyOrigin {
    guard let id, writableVaultStores.contains(where: { $0.id == id }) else {
      throw Failure(L("Monte uma conexão S3 de rede com permissão de escrita."))
    }
    let origin = try CopyOrigin(self, id: id)
    try origin.requireAvailable(self)
    return origin
  }

  func sendVault(_ plan: S3VaultUpload, control: DownloadControl) async throws {
    let id = plan.profileID
    let origin = try vaultOrigin(id)
    let storage = origin.bridge.storage
    try plan.requireDestination(storage)
    try await inspectCopyFolder(plan.local)
    try origin.requireAvailable(self)
    try plan.requireDestination(storage)
    try control.checkCancelled()
    working[id] = L("Copiando e verificando no S3…")
    copies[id] = CopyJob(
      id: id, path: L("Enviar cofre ao S3"), control: control, total: plan.bytes,
      indicatorPaths: [plan.prefix])
    let updates = reviewedUpdates(id, control: control)
    defer {
      updates.finish()
      if copies[id]?.control === control {
        copies[id] = nil
        working[id] = nil
      }
    }
    do {
      try await plan.send(to: storage, control: control, observe: updates.submit)
      remember(L("Envio confirmado") + " · " + storage.profile.name)
    } catch {
      remember(L("Confira o lote no S3") + " · " + storage.profile.name)
      throw error
    }
  }
}
