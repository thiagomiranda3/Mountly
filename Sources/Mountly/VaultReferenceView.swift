import AppKit
import MountCore
import SwiftUI

struct VaultReferenceView: View {
  let value: VaultReference
  @State private var copied: Bool?

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(L("Guarde este identificador em outro lugar para reconhecer esta versão do cofre."))
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      // Wrapping a long hexadecimal string can insert a visible hyphen
      // which is not in the identifier. Keep the selectable text exact.
      Text(verbatim: value.text)
        .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
        .lineLimit(1).minimumScaleFactor(0.7).privacySensitive()
      Button {
        copied = Self.copy(value, to: .general)
      } label: {
        Label(
          copied == true ? L("Identificador copiado") : L("Copiar identificador"),
          systemImage: copied == true ? "checkmark" : "doc.on.doc")
      }
      if copied == false {
        Text(L("Não foi possível copiar o identificador.")).font(.callout).foregroundStyle(.red)
      }
    }
  }

  static func copy(_ value: VaultReference, to board: NSPasteboard) -> Bool {
    board.clearContents()
    return board.setString(value.text, forType: .string)
  }
}
