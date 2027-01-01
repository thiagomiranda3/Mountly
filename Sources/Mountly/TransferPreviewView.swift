import AppKit
import MountCore
import SwiftUI

func previewProgress(_ count: Int) -> String {
  count == 1 ? L("1 item analisado") : String(format: L("%d itens analisados"), count)
}

/// Keep a review available while the menu is closed. Closing the window
/// releases the whole plan and cancels any outstanding listing task.
@MainActor final class TransferPreviewWindow: NSObject, NSWindowDelegate {
  private weak var model: Manager?
  private let onClose: (() -> Void)?
  let window: NSWindow

  convenience init(_ model: Manager, from: ComparisonFolder, to: ComparisonFolder) {
    self.init(model, content: TransferPreviewView(model: model, left: from, right: to))
  }

  init(
    _ model: Manager, title: String = L("Simular transferência"), onClose: (() -> Void)? = nil,
    content: some View
  ) {
    self.onClose = onClose
    self.model = model
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 716, height: 534),
      styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered,
      defer: false)
    super.init()
    window.title = title
    window.isReleasedWhenClosed = false
    window.delegate = self
    let controller = NSHostingController(rootView: content)
    controller.sizingOptions = .minSize
    window.contentViewController = controller
    window.setContentSize(NSSize(width: 716, height: 534))
    window.center()
  }

  func windowWillClose(_ notification: Notification) {
    onClose?()
    window.contentViewController = nil
    if model?.transferPreview === self { model?.transferPreview = nil }
  }
}

extension Manager {
  func showPreview(from: ComparisonFolder, to: ComparisonFolder) {
    presentPreview(TransferPreviewWindow(self, from: from, to: to))
  }

  func presentPreview(_ create: @autoclosure () -> TransferPreviewWindow) {
    if let current = transferPreview, let sheet = current.window.attachedSheet {
      NSApp.activate(ignoringOtherApps: true)
      current.window.makeKeyAndOrderFront(nil)
      sheet.makeKeyAndOrderFront(nil)
      return
    }
    transferPreview?.window.close()
    let preview = create()
    transferPreview = preview
    NSApp.activate(ignoringOtherApps: true)
    preview.window.makeKeyAndOrderFront(nil)
  }
}

struct TransferPreviewView: View {
  let model: Manager
  let left: ComparisonFolder, right: ComparisonFolder
  var selection: LocalTransferSelection?
  var mount: MountedOrigin?
  var reselect: (() -> Void)?
  @State var plan: TransferPreview?
  @State private var reverse = false
  @State private var generation = 0
  @State private var processed = 0
  @State private var issue: String?

  private var origin: ComparisonFolder { reverse ? right : left }
  private var target: ComparisonFolder { reverse ? left : right }

  private func reload() {
    plan = nil
    processed = 0
    issue = nil
    generation &+= 1
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 12) {
        if let reselect { icon("chevron.backward", L("Escolher outros itens"), reselect) }
        VStack(alignment: .leading, spacing: 7) {
          path(
            L("Origem"),
            selection?.receivedAttachments == true
              ? L("Anexos recebidos neste Mac") : origin.label)
          path(L("Destino"), target.label)
        }
        Spacer(minLength: 6)
        if let selection {
          Label(
            (selection.receivedAttachments ? L("Anexos") : L("Seleção do Finder"))
              + " · " + selection.count.formatted(),
            systemImage: selection.receivedAttachments ? "paperclip" : "doc.on.doc"
          )
          .font(.callout).lineLimit(1).fixedSize()
        } else {
          Button {
            reverse.toggle()
            reload()
          } label: {
            Label(L("Inverter"), systemImage: "arrow.up.arrow.down")
          }.help(L("Inverter a direção da simulação"))
        }
        Button(action: reload) {
          Label(L("Atualizar"), systemImage: "arrow.clockwise")
        }
      }
      if let plan {
        PreviewResults(model: model, plan: plan).id(generation)
      } else if let issue {
        ContentUnavailableView(
          L("Não foi possível concluir a simulação"),
          systemImage: "exclamationmark.triangle", description: Text(issue))
      } else {
        VStack(spacing: 12) {
          ProgressView().controlSize(.small)
          Text(
            processed == 0
              ? L("Listando pastas…") : previewProgress(processed))
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
      }
      Label(
        plan?.offersDownload == true || plan?.offersS3Upload == true
          ? L("Revise os itens novos do filtro antes de confirmar a cópia.")
          : L("Esta simulação só consulta as listagens. Nenhum arquivo será alterado."),
        systemImage: "info.circle"
      ).foregroundStyle(.secondary).font(.callout)
    }
    .padding(20)
    .frame(minWidth: 640, minHeight: 430)
    .background(Color(nsColor: .windowBackgroundColor))
    .task(id: generation) {
      guard plan == nil else { return }
      let current = generation
      do {
        try mount?.requireMounted(model)
        let result = try await TransferPreview.load(from: origin, to: target, selection: selection)
        { count in
          await MainActor.run {
            if current == generation { processed = count }
          }
        }
        try Task.checkCancellation()
        try mount?.requireMounted(model)
        if current == generation { plan = result }
      } catch {
        if !Task.isCancelled && current == generation { issue = error.localizedDescription }
      }
    }
  }

  private func path(_ title: String, _ label: String) -> some View {
    HStack(spacing: 8) {
      Text(title).font(.callout).foregroundStyle(.secondary).lineLimit(1)
        .frame(width: 80, alignment: .leading)
      Text(label).lineLimit(1).truncationMode(.middle).help(label)
        .textSelection(.enabled)
    }
  }
}

struct PreviewResults: View {
  let model: Manager
  let plan: TransferPreview
  private struct Request: Identifiable {
    let id = UUID()
    let matching: [Int]?
    var checking = false
    var previous: ContentReport?
  }
  @State private var pending: Request?
  @State var lastCheck: ContentReport?
  private struct Filter: Equatable {
    var query = ""
    var action: TransferPreview.Action?
    var active: Bool { !query.isEmpty || action != nil }
  }
  @State private var filter = Filter()
  @State private var applied = Filter()
  @State private var indices = [Int]()
  @State private var includesNewItems = false
  @State private var includesUnchecked = false
  @State private var offset = 0
  private let pageSize = 100

  private var count: Int { applied.active ? indices.count : plan.items.count }
  private var page: [TransferPreview.Item] {
    guard offset < count else { return [] }
    let range = offset..<min(count, offset + pageSize)
    if applied.active { return indices[range].map { plan.items[$0] } }
    return Array(plan.items[range])
  }

  private func size(_ bytes: Int64) -> String {
    bytes == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      summary
      HStack {
        HStack {
          Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
          TextField(L("Filtrar caminhos"), text: $filter.query).textFieldStyle(.plain)
          if !filter.query.isEmpty {
            icon("xmark.circle.fill", L("Limpar filtro")) { filter.query = "" }
          }
        }.padding(.vertical, 5).padding(.horizontal, 8)
          .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
        Picker(L("Mostrar"), selection: $filter.action) {
          Text(L("Todos os itens")).tag(TransferPreview.Action?.none)
          Text(L("Novos")).tag(TransferPreview.Action.create as TransferPreview.Action?)
          Text(L("Conflitos")).tag(TransferPreview.Action.conflict as TransferPreview.Action?)
          Text(L("Não conferidos")).tag(TransferPreview.Action.unchecked as TransferPreview.Action?)
          Text(L("Manter")).tag(TransferPreview.Action.preserve as TransferPreview.Action?)
        }.frame(width: 220)
        if let lastCheck {
          Button {
            pending = Request(matching: nil, previous: lastCheck)
          } label: {
            Label(L("Última conferência"), systemImage: "clock.arrow.circlepath")
          }.controlSize(.small).help(L("Reabrir o último resultado sem ler novamente os arquivos"))
        }
      }
      if filter != applied {
        ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if count == 0 {
        Text(L("Nenhum item encontrado.")).foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        table
        HStack {
          Text("\(offset + 1)–\(min(count, offset + pageSize)) / \(count)")
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
          Spacer()
          if count > pageSize {
            Button(L("Anterior")) { offset -= pageSize }.disabled(offset == 0)
            Button(L("Próxima")) { offset += pageSize }.disabled(offset + pageSize >= count)
          }
          if applied.active ? includesUnchecked : plan.unchecked > 0 {
            Button(L("Conferir conteúdo…")) {
              pending = Request(matching: applied.active ? indices : nil, checking: true)
            }.controlSize(.regular).help(
              L("Conferir arquivos de mesmo nome e tamanho em todas as páginas do filtro"))
          }
          if (plan.offersDownload || plan.offersS3Upload) && (!applied.active || includesNewItems) {
            Button(L("Revisar novos…")) {
              pending = Request(matching: applied.active ? indices : nil)
            }.controlSize(.regular).help(L("Revisar os novos itens do filtro em todas as páginas"))
          }
        }.controlSize(.small)
      }
    }
    .sheet(item: $pending) { request in
      if let previous = request.previous {
        ContentReviewView(
          plan: plan, matching: nil, report: previous, outcome: previous.firstOutcome
        )
        .presentationSizing(.fitted)
      } else if request.checking {
        ContentReviewView(plan: plan, matching: request.matching, completed: { lastCheck = $0 })
          .presentationSizing(.fitted)
      } else if plan.offersS3Upload {
        S3AdditionReviewView(model: model, plan: plan, matching: request.matching)
          .presentationSizing(.fitted)
      } else {
        AdditionReviewView(model: model, plan: plan, matching: request.matching)
          .presentationSizing(.fitted)
      }
    }
    .task(id: filter) {
      let requested = filter
      if requested == applied { return }
      do {
        if !requested.query.isEmpty { try await Task.sleep(for: .milliseconds(140)) }
        let result =
          requested.active
          ? try await plan.filtered(action: requested.action, query: requested.query)
          : (indices: [Int](), includesNewItems: false, includesUnchecked: false)
        try Task.checkCancellation()
        guard filter == requested else { return }
        offset = 0
        indices = result.indices
        includesNewItems = result.includesNewItems
        includesUnchecked = result.includesUnchecked
        applied = requested
      } catch { return }
    }
  }

  private var summary: some View {
    HStack(spacing: 12) {
      metric(L("Novos arquivos"), String(plan.files), .primary)
      metric(L("Novas pastas"), String(plan.folders), .primary)
      metric(L("A copiar"), size(plan.bytes), .accentColor)
      metric(L("Manter"), String(plan.preserved), .primary)
      metric(L("Não conferidos"), String(plan.unchecked), .primary)
      metric(L("Conflitos"), String(plan.conflicts), plan.conflicts > 0 ? .orange : .primary)
    }
    .padding(12).background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
  }

  private func metric(_ title: String, _ value: String, _ color: Color) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(title).font(.caption).foregroundStyle(.secondary)
      Text(value).font(.headline.monospacedDigit()).foregroundStyle(color)
    }.frame(maxWidth: .infinity, alignment: .leading)
      .lineLimit(1).minimumScaleFactor(0.8).help(title + " · " + value)
  }

  private var table: some View {
    Table(page) {
      TableColumn(L("Caminho")) { item in
        Label(item.id, systemImage: item.directory ? "folder" : "doc")
          .lineLimit(1).truncationMode(.middle)
          .help([item.id, item.otherName].compactMap { $0 }.joined(separator: "\n"))
      }
      TableColumn(L("Tamanho")) { item in
        Text(item.size.map(size) ?? "—").font(.callout.monospacedDigit()).foregroundStyle(
          .secondary)
      }.width(95)
      TableColumn(L("Resultado")) { item in
        result(item).font(.callout)
      }.width(172)
    }.id(offset).clipShape(RoundedRectangle(cornerRadius: 8))
  }

  @ViewBuilder private func result(_ item: TransferPreview.Item) -> some View {
    switch item.action {
    case .create:
      Text(item.directory ? L("Criar pasta") : L("Novo arquivo")).foregroundStyle(.blue)
    case .preserve: Text(L("Manter")).foregroundStyle(.secondary)
    case .unchecked: Text(L("Não conferido")).foregroundStyle(.secondary)
    case .conflict:
      Label(reason(item.conflict), systemImage: "exclamationmark.triangle")
        .foregroundStyle(.orange)
    }
  }

  private func reason(_ conflict: TransferPreview.Conflict?) -> String {
    switch conflict {
    case .spelling: L("Nomes equivalentes")
    case .kind: L("Tipos diferentes")
    case .length: L("Tamanhos diferentes")
    case .unsupported: L("Item incompatível")
    case .unwritable: L("Caminho muito longo.")
    case nil: L("Conflito")
    }
  }
}
