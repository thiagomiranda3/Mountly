import MountCore
import SwiftUI

struct BatchNameView: View {
  @ObservedObject var state: BatchNameModel
  @State private var confirmation: BatchNameReview?

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 12) {
        Image(systemName: state.duplicating ? "doc.on.doc" : "pencil.and.list.clipboard")
          .font(.title2).foregroundStyle(Color.accentColor)
        VStack(alignment: .leading, spacing: 3) {
          Text(state.title).font(.title3.bold())
          Text(
            state.storage.profile.name + " · " + state.storage.profile.kind.label + " · /" + path
          )
          .font(.callout).foregroundStyle(.secondary).lineLimit(1)
          .truncationMode(.middle).help(path)
          if let target {
            Label(L("Destino") + " · /" + target, systemImage: "folder")
              .font(.callout).lineLimit(1).truncationMode(.middle).help("/" + target)
              .textSelection(.enabled)
          }
        }
        Spacer()
        actions.disabled(state.busy)
      }
      Divider()
      Group {
        switch state.screen {
        case .select:
          if let folder = state.folder {
            BatchSelectionView(state: state, folder: folder).id(folder.id)
          } else {
            Spacer()
          }
        case .preview(let plan):
          preview(plan)
        case .reviewed(let checked):
          preview(checked.preview, approval: checked)
        case .report(let record):
          report(record)
        case .history(let page):
          history(page)
        }
      }
      .disabled(state.busy)
      if let activity = state.activity {
        HStack(spacing: 10) {
          ProgressView().controlSize(.small)
          Text(state.stopping ? L("Cancelando…") : activity)
          Spacer()
          Button(L("Cancelar")) { state.cancel() }.disabled(state.stopping)
        }
      }
      if let issue = state.issue {
        Label(issue, systemImage: "exclamationmark.triangle")
          .foregroundStyle(.orange).lineLimit(3).help(issue).textSelection(.enabled)
      } else if let message = state.message {
        Label(message, systemImage: "info.circle").lineLimit(3).help(message).textSelection(
          .enabled)
      }
    }
    .padding(20)
    .frame(minWidth: 640, minHeight: 480)
    .background(Color(nsColor: .windowBackgroundColor))
    .onAppear { state.start() }
    .alert(
      state.duplicating
        ? String(format: L("Criar as cópias no %@?"), state.service)
        : L("Renomear os arquivos conferidos?"),
      isPresented: Binding(
        get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
      presenting: confirmation
    ) { approval in
      if state.duplicating {
        Button(L("Criar cópias")) { state.execute(approval) }
      } else {
        Button(L("Renomear"), role: .destructive) { state.execute(approval) }
      }
      Button(L("Cancelar"), role: .cancel) {}
    } message: { approval in
      Text(
        String(
          format: L("Arquivos selecionados em %@ · %d"), state.storage.profile.name,
          approval.preview.pairs.count)
          + (approval.preview.copyTo.map { "\n" + L("Destino") + " · /" + $0 } ?? "")
          + "\n\n"
          + (state.operation == .renameS3
            ? L(
              "O S3 cria uma cópia e marca o nome antigo como excluído. Uma interrupção pode deixar ambos os nomes. O Mountly para no primeiro problema."
            )
            : state.duplicating
              ? String(
                format: L(
                  "Os originais serão mantidos. Se o lote parar, as cópias já criadas ficarão no %@."
                ),
                state.service)
              : L(
                "Cada arquivo será renomeado separadamente no servidor. Se o lote parar, as alterações confirmadas serão mantidas."
              )))
    }
  }

  private var target: String? {
    if case .report(let record) = state.screen { return record.copyTo }
    return state.currentPlan?.copyTo
  }

  private var path: String {
    if case .report(let record) = state.screen { return record.directory }
    if case .history = state.screen { return "" }
    return state.currentPlan?.path ?? state.directory
  }

  @ViewBuilder private var actions: some View {
    switch state.screen {
    case .select:
      if state.canStart {
        icon("arrow.clockwise", L("Atualizar pasta"), state.reload)
      }
      Button(L("Histórico")) { state.history(0) }
    case .preview, .reviewed:
      Button(state.currentPlan?.predecessor == nil ? L("Editar seleção") : L("Voltar ao lote")) {
        state.select()
      }
    case .history:
      icon("arrow.clockwise", L("Atualizar")) { state.history() }
      if state.canStart { Button(L("Nova seleção")) { state.reload() } }
    case .report:
      Button(L("Histórico")) { state.history() }
      if state.canStart { Button(L("Nova seleção")) { state.reload() } }
    }
  }

  @ViewBuilder private func preview(
    _ plan: BatchNameFolder.Preview, approval: BatchNameReview? = nil
  ) -> some View {
    HStack {
      Label(
        approval == nil ? L("Prévia dos nomes") : L("Conteúdo conferido"),
        systemImage: approval == nil ? "list.bullet" : "checkmark.circle.fill"
      )
      .font(.headline).foregroundStyle(approval == nil ? Color.primary : Color.green)
      Spacer()
      Text("\(plan.pairs.count) · " + bytes(plan.bytes)).foregroundStyle(.secondary)
    }
    if plan.predecessor != nil {
      Text(
        L(
          "Só os itens sem tentativa estão nesta prévia. Os originais precisam coincidir com os do lote anterior."
        )
      )
      .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    pairs(plan.pairs)
    if let approval {
      Text(
        state.operation == .renameS3
          ? String(
            format: L(
              "O Mac lerá cerca de %@ após a confirmação. Se houver dúvida, o original ficará disponível em Recuperação → Renomeações."
            ), bytes(plan.bytes * 4))
          : state.duplicating
            ? String(
              format: L(
                "Após a confirmação, o Mac lerá cerca de %@ para verificar as cópias. Use um serviço que respeite a criação condicional."
              ), bytes(plan.bytes * 3))
            : L(
              "O Mountly confere o original antes de cada alteração e mantém uma cópia local se a resposta do servidor for incerta."
            )
      )
      .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack {
        Spacer()
        Button(state.duplicating ? L("Criar cópias…") : L("Renomear no servidor…")) {
          confirmation = approval
        }.buttonStyle(
          .borderedProminent)
      }
    } else {
      Text(
        state.operation == .renameS3
          ? String(
            format: L(
              "Requer versionamento ativo e acesso ao histórico do S3. A conferência lê %@ sem alterar arquivos. Pode haver cobrança por tráfego e armazenamento."
            ), bytes(plan.bytes))
          : state.duplicating
            ? String(
              format: L(
                "Conferir lê %@ sem criar cópias. O serviço pode cobrar pelo tráfego e pelo armazenamento."
              ), bytes(plan.bytes))
            : L(
              "Conferir lê o conteúdo dos arquivos selecionados sem renomear nada. Você ainda poderá revisar a seleção."
            )
      )
      .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      HStack {
        Spacer()
        Button(L("Conferir conteúdo")) { state.review() }.buttonStyle(.borderedProminent)
      }
    }
  }

  private func pairs(_ values: [BatchNameFolder.Pair], record: BatchNameRecord? = nil) -> some View
  {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        Text(L("Nome original")).frame(maxWidth: .infinity, alignment: .leading)
        Color.clear.frame(width: 14, height: 1)
        Text(target == nil ? L("Novo nome") : L("Nome da cópia")).frame(
          maxWidth: .infinity, alignment: .leading)
        Text(record == nil ? L("Tamanho") : L("Resultado")).frame(width: 136, alignment: .trailing)
      }.font(.caption.bold()).foregroundStyle(.secondary).padding(.horizontal, 12).padding(
        .vertical, 8)
      Divider()
      ScrollView {
        LazyVStack(spacing: 0) {
          ForEach(values.indices, id: \.self) { index in
            let pair = values[index]
            HStack(spacing: 12) {
              filename(pair.from.name)
              Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary).frame(
                width: 14)
              filename(pair.to)
              Group {
                if let record {
                  outcome(record.outcome(index))
                } else {
                  Text(bytes(pair.from.size)).foregroundStyle(.secondary)
                }
              }.font(.callout).frame(width: 136, alignment: .trailing)
            }.padding(.horizontal, 12).frame(minHeight: 34)
              .background(index.isMultiple(of: 2) ? Color.clear : Color.secondary.opacity(0.06))
          }
        }
      }
    }
    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
    .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.secondary.opacity(0.16)))
  }

  private func filename(_ value: String) -> some View {
    Text(verbatim: value).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
      .frame(maxWidth: .infinity, alignment: .leading).help(value)
  }

  @ViewBuilder private func outcome(_ value: BatchNameRecord.Outcome) -> some View {
    switch value {
    case .confirmed:
      Label(L("Confirmado"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
    case .uncertain:
      Label(L("Conferir"), systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
    case .unattempted:
      Label(L("Sem tentativa"), systemImage: "minus.circle").foregroundStyle(.secondary)
    case .missing:
      Label(L("Sem registro"), systemImage: "questionmark.circle").foregroundStyle(.secondary)
    }
  }

  @ViewBuilder private func report(_ record: BatchNameRecord) -> some View {
    HStack {
      Text(String(format: L("Confirmados · %d de %d"), record.confirmed, record.pairs.count)).font(
        .headline)
      Spacer()
      Text(record.started.formatted(date: .abbreviated, time: .standard)).foregroundStyle(
        .secondary)
    }
    pairs(record.pairs, record: record)
    if let index = record.uncertain {
      Text(
        state.duplicating
          ? String(format: L("O %@ pode ter criado esta cópia."), state.service)
          : L(
            "Confira os dois nomes antes de tentar novamente. O original está reservado para recuperação."
          )
      )
      .fixedSize(horizontal: false, vertical: true)
      HStack {
        filename(record.pairs[index].from.name)
        if state.canStart {
          Button(L("Conferir no servidor")) { state.observe(record) }
        }
        if !state.duplicating {
          Button(L("Salvar original…")) { state.save(record) }.buttonStyle(.borderedProminent)
        }
      }
    } else {
      Text(L("O resultado mostra o que este Mac confirmou durante o lote."))
        .font(.callout).foregroundStyle(.secondary)
    }
    if record.unattempted > 0 {
      if record.continued {
        HStack {
          Text(L("Os itens sem tentativa seguiram em outro lote."))
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          Spacer()
          Button(L("Ver continuação")) { state.continuation() }
        }
      } else if !record.canContinue {
        Text(
          String(
            format: L(
              "O encerramento do lote não foi registrado. Confira o %@ antes de fazer outra seleção."
            ), state.service)
        )
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      } else if state.canStart {
        HStack {
          Spacer()
          Button(String(format: L("Revisar itens sem tentativa (%d)…"), record.unattempted)) {
            state.remaining()
          }
        }
      }
    }
  }

  @ViewBuilder private func history(_ page: BatchReceipts.HistoryPage) -> some View {
    Label(
      state.duplicating ? L("Histórico de duplicações") : L("Histórico de renomeações"),
      systemImage: "clock.arrow.circlepath"
    ).font(.headline)
    Text(L("Abrir um registro lê o resultado salvo neste Mac. Nenhuma operação será repetida."))
      .font(.callout).foregroundStyle(.secondary)
    if page.total == 0 {
      ContentUnavailableView(L("Nenhum lote para revisar."), systemImage: "list.bullet.rectangle")
    } else {
      ForEach(page.records) { row in
        HStack {
          VStack(alignment: .leading, spacing: 3) {
            Text(row.date.formatted(date: .long, time: .standard))
            Text(row.id.lastPathComponent).font(.caption.monospaced())
              .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
          }
          Spacer()
          if row.recognized {
            Button(L("Ver resultado")) { state.report(row) }
          }
          Button(L("Mostrar no Finder")) {
            NSWorkspace.shared.activateFileViewerSelecting([row.id])
          }
        }
        Divider()
      }
      Spacer(minLength: 0)
      if page.total > BatchReceipts.HistoryPage.limit {
        RecoveryPageControls(
          index: page.index, total: page.total, limit: BatchReceipts.HistoryPage.limit,
          count: page.records.count, select: { state.history($0) })
      }
    }
  }
}

private func bytes(_ count: Int64) -> String {
  ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
}

private struct BatchSelectionView: View {
  @ObservedObject var state: BatchNameModel
  let folder: BatchNameFolder
  @State private var query = ""
  @State private var filtered: [Int]?
  @State private var number = 0
  @State private var completedQuery = ""
  private static let pageSize = 64
  private var count: Int { filtered?.count ?? folder.files.count }
  private var limit: Int { BatchNameFolder.limit }
  private var ready: Bool { completedQuery == query }
  private var visible: [Int] {
    let first = min(number * Self.pageSize, count)
    let range = first..<min(first + Self.pageSize, count)
    if let filtered { return Array(filtered[range]) }
    return Array(range)
  }

  var body: some View {
    let rows = visible
    let all = !rows.isEmpty && rows.allSatisfy(state.selection.contains)
    HStack {
      TextField(L("Filtrar arquivos"), text: $query).textFieldStyle(.roundedBorder)
      Button(all ? L("Desmarcar página") : L("Marcar página")) {
        if all { state.selection.subtract(rows) } else { state.selection.formUnion(rows) }
      }.disabled(!ready || rows.isEmpty || (!all && state.selection.union(rows).count > limit))
      Button(L("Limpar seleção")) { state.selection.removeAll() }.disabled(state.selection.isEmpty)
    }
    Group {
      if !ready {
        ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if count == 0 {
        ContentUnavailableView(
          L("Nenhum arquivo compatível"), systemImage: "doc",
          description: Text(L("Escolha arquivos visíveis com versão forte e nomes únicos.")))
      } else {
        selection(rows)
      }
    }
    .task(id: query) {
      let current = query
      do {
        if current.isEmpty {
          filtered = nil
        } else {
          let next = try await Self.match(folder.files, text: current)
          try Task.checkCancellation()
          guard current == query else { return }
          filtered = next
        }
        number = 0
        completedQuery = current
      } catch {}
    }
    HStack {
      Text(String(format: L("Pastas e itens incompatíveis · %d"), folder.excluded))
        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
      Spacer()
      if count > Self.pageSize {
        RecoveryPageControls(
          index: number, total: count, limit: Self.pageSize, count: rows.count,
          select: { number = $0 })
      }
    }
    Divider()
    if state.duplicating {
      HStack(spacing: 8) {
        Label(L("Destino"), systemImage: "folder").foregroundStyle(.secondary)
        if let target = state.copyTo {
          Text(verbatim: "/" + target).lineLimit(1).truncationMode(.middle).help("/" + target)
          Spacer(minLength: 0)
          Button(L("Mesma pasta")) { state.sameFolder() }
        } else {
          Text(L("Mesma pasta"))
          Spacer()
        }
        Button(L("Escolher pasta…")) { state.chooseDestination() }
      }
    }
    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
      GridRow {
        Text(L("Adicionar"))
        TextField(L("Prefixo"), text: $state.rule.prefix)
        TextField(L("Sufixo antes da extensão"), text: $state.rule.suffix)
      }
      GridRow {
        Text(L("Substituir"))
        TextField(L("Localizar no nome"), text: $state.rule.find)
        TextField(L("Substituir por"), text: $state.rule.replacement)
      }
    }
    .textFieldStyle(.roundedBorder)
    HStack {
      Text(String(format: L("Seleção · %d/%d"), state.selection.count, limit))
        .foregroundStyle(.secondary)
      Spacer()
      if state.copyTo != nil && state.rule == BatchNameFolder.Rule() {
        Text(L("Para manter os nomes, deixe os campos em branco."))
          .font(.caption).foregroundStyle(.secondary).lineLimit(2)
      }
      Button(L("Ver prévia")) { state.preview() }.buttonStyle(.borderedProminent)
        .disabled(
          state.selection.isEmpty || (state.copyTo == nil && state.rule == BatchNameFolder.Rule()))
    }
  }

  private func selection(_ rows: [Int]) -> some View {
    ScrollView {
      LazyVStack(spacing: 0) {
        ForEach(rows, id: \.self) { i in
          let entry = folder.files[i]
          let selected = state.selection.contains(i)
          Toggle(
            isOn: Binding(
              get: { state.selection.contains(i) },
              set: { on in
                if on && state.selection.count < limit { state.selection.insert(i) }
                if !on { state.selection.remove(i) }
              }
            )
          ) {
            HStack {
              Image(systemName: "doc").foregroundStyle(.secondary)
              Text(verbatim: entry.name).lineLimit(1).truncationMode(.middle).help(entry.name)
              Spacer()
              Text(bytes(entry.size)).font(.callout).foregroundStyle(.secondary)
            }.contentShape(Rectangle())
          }
          .toggleStyle(.checkbox)
          .disabled(!selected && state.selection.count >= limit)
          .padding(.horizontal, 12).frame(height: 32)
          .background(selected ? Color.accentColor.opacity(0.09) : Color.clear)
        }
      }
    }.id(number)
      .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
      .clipShape(RoundedRectangle(cornerRadius: 9))
      .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.secondary.opacity(0.16)))
  }

  @concurrent private static func match(_ files: [Entry], text: String) async throws -> [Int] {
    var indices = [Int]()
    for i in files.indices {
      if i.isMultiple(of: 128) { try Task.checkCancellation() }
      if files[i].name.localizedStandardContains(text) { indices.append(i) }
    }
    return indices
  }
}
