import MountCore
import SwiftUI

struct OfflineBatchOffer: View {
  @State private var list: OfflineBatchPicker
  let choose: (OfflineBatchChoice) -> Void
  @State private var page = 0
  private let limit = 4

  init(list: OfflineBatchPicker, choose: @escaping (OfflineBatchChoice) -> Void) {
    _list = State(initialValue: list)
    _query = State(initialValue: list.term)
    self.choose = choose
  }

  init(choice: OfflineBatchChoice, choose: @escaping (OfflineBatchChoice) -> Void) {
    self.init(list: OfflineBatchPicker(choice), choose: choose)
  }

  private struct Request {
    let id = UUID()
    let query: String
    let checkedOnly: Bool
    let action: OfflineBatchPicker.Action?
  }

  @State private var request: Request?
  @State private var query: String
  private var checkedOnly: Bool { request?.checkedOnly ?? list.checkedOnly }

  private func filter(_ value: String, checkedOnly: Bool) {
    query = value
    request = Request(query: value, checkedOnly: checkedOnly, action: nil)
  }

  private func apply(_ action: OfflineBatchPicker.Action) {
    guard request == nil else { return }
    request = Request(query: query, checkedOnly: list.checkedOnly, action: action)
  }

  @MainActor private func update(_ job: Request) async {
    do {
      let result: OfflineBatchPicker
      if let action = job.action {
        result = try await list.applying(action)
      } else {
        if !job.query.isEmpty { try await Task.sleep(for: .milliseconds(130)) }
        result = try await list.filtered(by: job.query, checkedOnly: job.checkedOnly)
      }
      guard !Task.isCancelled, request?.id == job.id else { return }
      if job.action == nil || result.count == 0 { page = 0 }
      list = result
      request = nil
    } catch {
      // A closed view or a newer filter owns the next update.
      guard !Task.isCancelled, request?.id == job.id else { return }
      query = list.term
      request = nil
    }
  }

  private var filterBar: some View {
    HStack {
      HStack {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
        TextField(
          L("Filtrar caminhos"),
          text: Binding(
            get: { query }, set: { filter($0, checkedOnly: checkedOnly) }
          )
        ).textFieldStyle(.plain)
        if !query.isEmpty {
          Button {
            filter("", checkedOnly: checkedOnly)
          } label: {
            Image(systemName: "xmark.circle.fill")
          }.buttonStyle(.plain).help(L("Limpar filtro")).accessibilityLabel(L("Limpar filtro"))
        }
      }
      .padding(.vertical, 5).padding(.horizontal, 8)
      .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
      Toggle(
        L("Só marcados"),
        isOn: Binding(
          get: { checkedOnly }, set: { filter(query, checkedOnly: $0) }
        )
      ).toggleStyle(.checkbox).fixedSize()
    }
    .disabled(request?.action != nil)
  }

  private var actions: some View {
    HStack {
      if list.term.isEmpty && !list.checkedOnly {
        Button(L("Todos")) { apply(.include) }.disabled(list.marked == list.count)
        Button(L("Limpar")) { apply(.exclude) }.disabled(list.marked == 0)
      } else {
        Button(L("Só estes")) { apply(.only) }
          .help(L("Marcar só os resultados de todas as páginas"))
          .disabled(list.count == 0 || (list.hidden == 0 && list.marked == list.count))
        Button(L("Marcar")) { apply(.include) }
          .help(L("Adicionar os resultados de todas as páginas"))
          .disabled(list.marked == list.count)
        Button(L("Desmarcar")) { apply(.exclude) }
          .help(L("Desmarcar os resultados de todas as páginas"))
          .disabled(list.marked == 0)
      }
    }.controlSize(.small)
  }

  @ViewBuilder private var rows: some View {
    let start = min(page * limit, list.count)
    let end = min(list.count, start + limit)
    if list.count == 0 {
      Text(L("Nenhum arquivo neste filtro.")).font(.callout).foregroundStyle(.secondary)
    }
    ForEach(start..<end, id: \.self) { position in
      if let index = list.index(at: position) {
        let file = list.choice.batch.files[index]
        HStack {
          Toggle(
            isOn: Binding(
              get: { list.choice.includes(index) },
              set: { enabled in
                guard request == nil else { return }
                list.set(index, at: position, enabled: enabled)
                if start >= list.count { page = max(0, page - 1) }
              }
            )
          ) {
            Text(verbatim: file.path).lineLimit(2).truncationMode(.middle)
          }
          .toggleStyle(.checkbox).help(file.path)
          Spacer(minLength: 4)
          Text(OfflineContentOffer.format(file.size)).font(.caption)
            .foregroundStyle(.secondary).fixedSize().help(file.size.formatted() + " bytes")
        }
      }
    }
    if list.count > limit {
      RecoveryPageControls(index: page, total: list.count, limit: limit, count: end - start) {
        page = $0
      }
    }
  }

  var body: some View {
    let choice = list.choice
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(L("Novos ou alterados")).font(.headline)
        Spacer()
        if request != nil {
          ProgressView().controlSize(.small)
        } else {
          Text("\(list.count) / \(choice.batch.count)").font(.caption).foregroundStyle(.secondary)
        }
      }
      if choice.batch.omitted > 0 {
        Text(
          L("Outros itens do relatório fora desta lista") + " · " + choice.batch.omitted.formatted()
        )
        .font(.caption).foregroundStyle(.secondary)
      }
      filterBar
      Group {
        actions
        rows
      }
      .disabled(request != nil)
      Divider()
      LabeledContent(L("Arquivos para salvar"), value: choice.count.formatted())
      LabeledContent(L("Tamanho"), value: OfflineContentOffer.format(choice.size))
        .help(choice.size.formatted() + " bytes")
      LabeledContent(
        L("Tráfego estimado"), value: OfflineContentOffer.format(choice.estimatedBytes)
      )
      .help(choice.estimatedBytes.formatted() + " bytes")
      Text(
        L(
          "Os caminhos serão mantidos dentro de uma pasta nova. Os rascunhos e o servidor ficam intactos."
        )
      )
      .font(.callout)
      Text(
        L(
          "Um arquivo sem comparação de conteúdo exige duas leituras. Retomar pode gerar tráfego extra."
        )
      )
      .font(.caption).foregroundStyle(.secondary)
      if list.hidden > 0 {
        Text(L("Marcados fora do filtro") + " · " + list.hidden.formatted())
          .font(.callout).foregroundStyle(.orange)
        Button(L("Revisar marcados…")) { filter("", checkedOnly: true) }
          .disabled(request != nil)
      } else {
        Button(L("Escolher destino…")) {
          if request == nil, let approved = list.export { choose(approved) }
        }.disabled(request != nil || list.export == nil)
      }
    }
    .monospacedDigit()
    .task(id: request?.id) { [request] in
      if let request { await update(request) }
    }
  }
}
