import MountCore
import SwiftUI

/// Both recovery lists clamp the requested index to the current contents.
/// Always navigate from the page actually returned by the reader.
struct RecoveryPageControls: View {
  let index: Int
  let total: Int
  let limit: Int
  let count: Int
  let select: (Int) -> Void

  private var final: Int { max(0, total - 1) / limit }

  private func jump(_ page: Int, _ image: String, _ title: String) -> some View {
    Button {
      select(page)
    } label: {
      Image(systemName: image)
    }
    .disabled(page == index || page < 0 || page > final)
    .help(title).accessibilityLabel(title)
  }

  var body: some View {
    let start = index * limit
    HStack(spacing: 8) {
      if final > 2 { jump(0, "chevron.left.2", L("Primeira página")) }
      jump(index - 1, "chevron.left", L("Página anterior"))
      Spacer()
      Text("\(start + 1)–\(start + count) / \(total)").monospacedDigit().font(.caption)
      Spacer()
      jump(index + 1, "chevron.right", L("Próxima página"))
      if final > 2 { jump(final, "chevron.right.2", L("Última página")) }
    }.controlSize(.small)
  }
}
