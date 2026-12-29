import MountCore
import SwiftUI

enum ReferenceChoice: CaseIterable {
  case current, file, folder, checksum, manifest

  var title: String {
    switch self {
    case .current: L("Sem referência externa")
    case .file: L("Arquivo original")
    case .folder: L("Pasta de originais")
    case .checksum: "SHA-256"
    case .manifest: L("Lista SHA-256")
    }
  }

  var hint: String {
    switch self {
    case .current: ""
    case .file: L("Escolha o original em outro disco local.")
    case .folder: L("Os caminhos na pasta devem coincidir com os do disco, a partir da raiz.")
    case .manifest:
      L("Use uma lista local do shasum -a 256 com caminhos relativos à raiz do disco.")
    case .checksum: L("Cole o SHA-256 obtido do original.")
    }
  }

  var single: Bool { self == .file || self == .checksum }

  func accepts(_ count: Int, input: String) -> Bool {
    guard count > 0, !single || count == 1 else { return false }
    return self != .checksum || EditSession.ReviewReference.validChecksum(input)
  }

  /// A declined panel must stop the review. Only the explicit current
  /// mode is allowed to continue without a reference.
  @MainActor func choose(_ input: String) throws -> EditSession.ReviewReference? {
    switch self {
    case .current: return nil
    case .checksum: return .checksum(input)
    case .file, .folder, .manifest:
      let panel = NSOpenPanel()
      panel.title = title
      panel.message = hint
      panel.prompt = L("Conferir")
      panel.allowsMultipleSelection = false
      panel.canChooseFiles = self != .folder
      panel.canChooseDirectories = self == .folder
      panel.canCreateDirectories = false
      panel.resolvesAliases = false
      guard panel.runModal() == .OK, let url = panel.url else { throw CancellationError() }
      if self == .folder { return .folder(url) }
      return self == .file ? .file(url) : .manifest(url)
    }
  }
}

extension Manager {
  func canCheckOriginal(_ id: UUID) -> Bool {
    guard let bridge = bridges[id], bridge.edits != nil else { return false }
    guard bridge.storage.profile.autoUpload == true else { return true }
    if case .paused = automaticStatus[id] { return true }
    return false
  }
}

struct ReferenceControls: View {
  @Binding var mode: ReferenceChoice
  @Binding var checksum: String
  let count: Int
  let canCheck: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Picker(L("Conferir com"), selection: $mode) {
        ForEach(ReferenceChoice.allCases, id: \.self) { choice in
          Text(choice.title).tag(choice)
        }
      }.pickerStyle(.menu).controlSize(.small).onChange(of: mode) { _, _ in checksum = "" }
      if mode != .current {
        if !canCheck {
          Text(L("Pause o envio automático antes de conferir o original.")).foregroundStyle(.orange)
        } else if mode.single && count > 1 {
          Text(L("Selecione um arquivo ou use uma pasta ou lista.")).foregroundStyle(.orange)
        } else {
          if mode == .checksum {
            TextField(L("SHA-256 do original"), text: $checksum)
              .textFieldStyle(.roundedBorder).font(.system(.caption, design: .monospaced))
              .autocorrectionDisabled().accessibilityLabel(L("SHA-256 do original"))
          }
          if mode == .checksum && !checksum.isEmpty
            && !EditSession.ReviewReference.validChecksum(checksum)
          {
            Text(L("Use 64 dígitos hexadecimais para o SHA-256.")).foregroundStyle(.orange)
          } else {
            Text(mode.hint).foregroundStyle(.secondary)
          }
        }
      }
    }.font(.caption).fixedSize(horizontal: false, vertical: true)
  }
}
