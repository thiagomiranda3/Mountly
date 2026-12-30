import MountCore
import SwiftUI

/// The menu reads the last result already in memory. Merely showing the
/// panel must never load a list, start a comparison or open a connection.
struct ListCheckNotice: View {
  let summary: OfflineVersionReport.Summary
  let open: () -> Void

  static func caption(_ summary: OfflineVersionReport.Summary) -> String? {
    caption(differences: summary.differences, uncertain: summary.uncertain)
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

extension Manager {
  /// Resolve only the list the user saw. Revalidate the mount and preference
  /// after async disk I/O, even if the replacement has the same name.
  func openCheckedList(_ reference: OfflineSelectionReference, id: UUID, session: EditSession)
    async throws -> (SavedOfflineSelection, Set<String>)
  {
    try Task.checkCancellation()
    let origin = try MountedOrigin(self, id: id)
    guard origin.bridge?.edits === session, mountCheck(id) == .saved(reference) else {
      throw Failure(L("A lista da conferência mudou. Abra a lista novamente."))
    }
    let result = try await session.openOfflineSelection(reference)
    try origin.requireMounted(self)
    guard mountCheck(id) == .saved(reference) else {
      throw Failure(L("A lista da conferência mudou. Abra a lista novamente."))
    }
    return result
  }
}
