import MountCore
import SwiftUI

extension FinderSaveWarnings {
  var title: String {
    let title =
      overflow == nil && items.allSatisfy { $0.operation == .save }
      ? L("Avisos de gravação") : L("Avisos de arquivos")
    guard !items.isEmpty else { return title }
    let suffix = overflow == nil ? "" : "+"
    return title + " (\(items.count)\(suffix))"
  }
}

struct SaveWarningList: View {
  @ObservedObject var model: Manager
  let selected: UUID?

  private var profiles: [Summary] {
    var profiles = model.profiles.filter { model.saveWarnings[$0.id] != nil }
    if let selected, let index = profiles.firstIndex(where: { $0.id == selected }), index > 0 {
      profiles.insert(profiles.remove(at: index), at: 0)
    }
    return profiles
  }

  var body: some View {
    ForEach(profiles) { profile in
      if let warnings = model.saveWarnings[profile.id] {
        ConnectionSaveWarnings(
          name: profile.name, warnings: warnings, selected: profile.id == selected
        ) { id in
          model.dismissSaveWarning(profile.id, warning: id)
        }
      }
    }
  }
}

private struct ConnectionSaveWarnings: View {
  let name: String
  let warnings: FinderSaveWarnings
  let dismiss: (UUID) -> Void
  @State private var expanded: Bool

  init(
    name: String, warnings: FinderSaveWarnings, selected: Bool, dismiss: @escaping (UUID) -> Void
  ) {
    self.name = name
    self.warnings = warnings
    self.dismiss = dismiss
    _expanded = State(initialValue: selected)
  }

  private func row(id: UUID, path: String?, message: String) -> some View {
    HStack(alignment: .top, spacing: 8) {
      VStack(alignment: .leading, spacing: 4) {
        if let path {
          Text(verbatim: path).font(.caption.weight(.semibold)).lineLimit(2)
            .truncationMode(.middle).help(path).textSelection(.enabled)
        }
        Text(verbatim: message).font(.caption).fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 0)
      icon("xmark", L("Dispensar aviso de arquivo") + " · " + (path ?? name)) { dismiss(id) }
        .help(L("Fechar o aviso mantém os arquivos e as pendências."))
    }
    .padding(.vertical, 4)
  }

  var body: some View {
    DisclosureGroup(isExpanded: $expanded) {
      ForEach(warnings.items) { warning in
        row(
          id: warning.id, path: warning.path.isEmpty ? L("Arquivo sem nome") : warning.path,
          message: warning.issue)
      }
      if let overflow = warnings.overflow {
        row(id: overflow, path: nil, message: FinderSaveWarnings.overflowMessage)
      }
    } label: {
      HStack {
        Text(verbatim: name).lineLimit(1).truncationMode(.middle)
        Spacer(minLength: 4)
        Text(warnings.title).foregroundStyle(.orange)
      }.font(.subheadline.weight(.medium))
    }
  }
}
