import MountCore
import SwiftUI

/// A single binding change also resets the page in each search view.
struct SearchFilterControl: View {
  @Binding var filter: SearchFilter

  var body: some View {
    HStack(spacing: 8) {
      Picker(
        L("Tipo de item"),
        selection: Binding(
          get: { filter.kind },
          set: { kind in
            if kind != filter.kind { filter = SearchFilter(kind) }
          })
      ) {
        Text(L("Todos")).tag(SearchFilter.Kind.all)
        Text(L("Arquivos")).tag(SearchFilter.Kind.files)
        Text(L("Pastas")).tag(SearchFilter.Kind.folders)
      }
      .labelsHidden().pickerStyle(.segmented).fixedSize()
      TextField(
        L("Extensão"),
        text: Binding(
          get: { filter.fileExtension },
          set: { value in
            guard filter.kind != .folders, value != filter.fileExtension else { return }
            filter = SearchFilter(.files, fileExtension: value)
          })
      )
      .textFieldStyle(.roundedBorder)
      .disabled(filter.kind == .folders)
      .help(L("Filtrar arquivos pela extensão exata, como pdf ou tar.gz."))
    }.controlSize(.small)
  }
}
