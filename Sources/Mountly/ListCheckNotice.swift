import MountCore
import SwiftUI

/// The menu reads the last result already in memory. Merely showing the
/// panel must never load a list, start a comparison or open a connection.
struct ListCheckNotice: View {
  let summary: OfflineVersionReport.Summary
  let open: () -> Void

  static func caption(_ summary: OfflineVersionReport.Summary) -> String? {
    switch summary.preparation {
    case .received, .waitingForReview: return L("Versões recebidas")
    default: break
    }
    if let differences = caption(differences: summary.differences, uncertain: summary.uncertain) {
      return differences
    }
    switch summary.preparation {
    case .lowSpace: return L("Lista offline · espaço insuficiente")
    case .overLimit: return L("Lista offline · acima do limite automático")
    case .review: return L("Lista offline · revisar versões")
    default: return nil
    }
  }

  static func caption(differences: Int, uncertain: Int) -> String? {
    guard differences > 0 || uncertain > 0 else { return nil }
    var parts = [L("Lista offline")]
    if differences > 0 {
      parts.append(
        differences.formatted() + " " + (differences == 1 ? L("diferença") : L("diferenças")))
    }
    if uncertain > 0 {
      parts.append(
        uncertain.formatted() + " " + (uncertain == 1 ? L("versão incerta") : L("versões incertas"))
      )
    }
    return parts.joined(separator: " · ")
  }

  var body: some View {
    if let caption = Self.caption(summary) {
      Button(action: open) {
        Label(caption, systemImage: "bookmark")
          .multilineTextAlignment(.leading)
          .fixedSize(horizontal: false, vertical: true)
      }
      .buttonStyle(.link)
      .font(.caption)
      .help(
        L("Abrir a lista da última conferência") + " · "
          + summary.completedAt.formatted(date: .numeric, time: .shortened)
      )
      .accessibilityHint(L("Abrir a lista da última conferência"))
    }
  }
}

/// A quiet result is appropriate for a completed preparation. If an
/// opted-in transfer could not run, surface it before the user goes offline.
struct ListCheckMenu: View {
  @ObservedObject var model: Manager
  let id: UUID
  let open: (OfflineSelectionReference) -> Void

  private var busy: Bool { model.working[id] != nil || model.copies[id] != nil }

  var body: some View {
    switch model.listChecks[id] {
    case .downloading(let files, let bytes):
      ListDownloadNotice(files: files, bytes: bytes) { model.yieldListCheck(id) }
    case .finished(let item, let summary):
      ListCheckNotice(summary: summary) { open(item.reference) }.disabled(busy)
    case .skippedNetwork, .skippedBusy, .incomplete:
      let scope = model.mountCheck(id)
      if scope.downloads, let reference = scope.reference {
        Button {
          open(reference)
        } label: {
          Label(L("Lista offline · preparação não concluída"), systemImage: "bookmark")
            .fixedSize(horizontal: false, vertical: true)
        }.buttonStyle(.link).font(.caption).disabled(busy)
      }
    case .checking, nil: EmptyView()
    }
  }
}

struct ListDownloadNotice: View {
  let files: Int
  let bytes: Int64
  let cancel: () -> Void

  static func size(_ files: Int, _ bytes: Int64) -> String {
    files.formatted() + " " + (files == 1 ? L("arquivo") : L("arquivos"))
      + " · " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
  }

  var body: some View {
    HStack {
      ProgressView().controlSize(.small)
      VStack(alignment: .leading, spacing: 2) {
        Text(L("Preparando a lista offline…"))
        Text(verbatim: Self.size(files, bytes)).foregroundStyle(.secondary)
      }
      Spacer()
      Button(L("Cancelar"), action: cancel)
    }
    .font(.caption).controlSize(.small)
  }
}

extension Manager {
  /// Resolve only the list the user saw. Revalidate the mount and preference
  /// after async disk I/O, even if the replacement has the same name.
  func openCheckedList(_ reference: OfflineSelectionReference, id: UUID, session: EditSession)
    async throws -> (SavedOfflineSelection, Set<String>)
  {
    try Task.checkCancellation()
    let origin = try MountedOrigin(self, id: id)
    guard origin.bridge?.edits === session, mountCheck(id).reference == reference else {
      throw Failure(L("A lista da conferência mudou. Abra a lista novamente."))
    }
    let result = try await session.openOfflineSelection(reference)
    try origin.requireMounted(self)
    guard mountCheck(id).reference == reference else {
      throw Failure(L("A lista da conferência mudou. Abra a lista novamente."))
    }
    return result
  }
}
