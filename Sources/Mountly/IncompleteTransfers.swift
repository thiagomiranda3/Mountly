import MountCore
import SwiftUI

struct IncompleteTransfers: View {
  @ObservedObject var model: Manager
  let storage: Storage
  let close: () -> Void
  @State private var page: IncompletePage?
  @State private var review: UploadReview?
  @State private var cursors = [UploadCursor]()
  @State private var filter = ""
  @State private var applied = ""
  @State private var reload = 0
  @State private var loading = false
  @State private var error: String?
  @State private var status: String?
  private var id: UUID { storage.profile.id }

  var body: some View {
    VStack(alignment: .leading, spacing: 9) {
      HStack {
        icon("chevron.backward", L("Voltar")) {
          if review != nil {
            review = nil
            error = nil
          } else {
            close()
          }
        }
        Text(L("Envios multipart")).font(.headline)
        Spacer()
        if loading { ProgressView().controlSize(.small) }
        icon("arrow.clockwise", L("Atualizar")) { search() }
      }
      if let error { Text(error).font(.caption).foregroundStyle(.orange) }
      if let status { Text(status).font(.caption).foregroundStyle(.secondary) }
      if let review {
        details(review)
      } else {
        HStack {
          TextField(L("Caminho relativo ou prefixo"), text: $filter).textFieldStyle(.roundedBorder)
            .onSubmit(search)
          Button(L("Buscar")) { search() }
        }
        if let page {
          if page.uploads.isEmpty {
            Text(L("Nenhum envio listado. Alguns servidores exigem o caminho completo do arquivo."))
              .font(.caption)
          } else {
            ScrollView {
              LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(page.uploads) { upload in
                  Button {
                    open(upload)
                  } label: {
                    VStack(alignment: .leading, spacing: 3) {
                      Text(upload.path).lineLimit(1).truncationMode(.middle).help(upload.path)
                      Text(upload.started.formatted() + " · " + String(upload.id.suffix(10))).font(
                        .caption
                      ).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                  }.buttonStyle(.plain)
                }
              }
            }.frame(height: 200)
          }
          HStack {
            Button(L("Anterior")) {
              cursors.removeLast()
              reload += 1
            }.disabled(cursors.isEmpty)
            Spacer()
            Text(String(cursors.count + 1))
            Spacer()
            Button(L("Próxima")) {
              if let next = page.next {
                cursors.append(next)
                reload += 1
              }
            }.disabled(page.next == nil)
          }.controlSize(.small)
        }
      }
    }.disabled(loading).task(id: reload) {
      loading = true
      defer { loading = false }
      page = nil
      review = nil
      error = nil
      do {
        let result = try await storage.incompleteUploads(after: cursors.last, filter: applied)
        try Task.checkCancellation()
        if let next = result.next, cursors.contains(next) {
          throw Failure(L("Listagem incompleta."))
        }
        page = result
      } catch {
        if !Task.isCancelled { self.error = error.localizedDescription }
      }
    }
  }

  private func search() {
    applied = filter
    status = nil
    cursors.removeAll()
    reload += 1
  }
  private func open(_ item: IncompleteUpload) {
    guard !loading else { return }
    loading = true
    error = nil
    status = nil
    Task {
      defer { loading = false }
      do { review = try await storage.reviewUpload(item) } catch {
        self.error = error.localizedDescription
      }
    }
  }
  private func size(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
  }
  @ViewBuilder private func details(_ plan: UploadReview) -> some View {
    Text(plan.upload.path).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
    Text(plan.upload.id).lineLimit(1).truncationMode(.middle).help(plan.upload.id).font(.caption)
    Text(
      plan.upload.started.formatted() + " · "
        + plan.upload.started.formatted(.relative(presentation: .named))
    ).font(.caption)
    LabeledContent(L("Partes"), value: String(plan.parts.count) + " · " + size(plan.bytes))
    if !plan.parts.isEmpty {
      ScrollView {
        LazyVStack {
          ForEach(plan.parts) { part in
            LabeledContent("#" + String(part.id), value: size(part.bytes))
          }
        }.font(.caption).monospacedDigit()
      }.frame(maxHeight: 96)
    }
    switch plan.origin {
    case .unknown:
      Text(L("Origem desconhecida. Pode ser outro Mac. O cancelamento está bloqueado.")).font(
        .caption)
    case .active:
      Text(L("Envio em uso neste Mac.")).font(.caption)
    case .pending:
      Text(L("Há uma pendência local. O arquivo será conferido antes de cancelar.")).font(.caption)
      Button(L("Cancelar este envio…"), role: .destructive) { confirm(plan) }.disabled(!free)
    }
  }
  private var free: Bool {
    model.bridges[id]?.storage === storage && model.working[id] == nil && model.copies[id] == nil
      && model.transfers[id] == nil
  }
  private func confirm(_ plan: UploadReview) {
    guard free else { return }
    do { try storage.checkSession(plan.session) } catch {
      self.error = error.localizedDescription
      review = nil
      return
    }
    let dialog = NSAlert()
    dialog.alertStyle = .warning
    dialog.messageText = L("Descartar estas partes no S3?")
    dialog.informativeText = [
      storage.profile.bucket + "/" + storage.profile.root.appendingRemote(plan.upload.path),
      plan.upload.id, plan.upload.started.formatted(),
      String(plan.parts.count) + " · " + size(plan.bytes),
      L("As partes serão descartadas no servidor. A pendência e o arquivo local serão mantidos."),
    ].joined(separator: "\n")
    dialog.addButton(withTitle: L("Voltar"))
    dialog.addButton(withTitle: L("Descartar partes"))
    guard dialog.runModal() == .alertSecondButtonReturn, free else { return }
    loading = true
    model.working[id] = L("Conferindo os dados…")
    Task {
      defer {
        model.working[id] = nil
        loading = false
      }
      do {
        try await storage.abortReviewed(plan)
        search()
        status = L("Envio cancelado. A pendência continua no Mac.")
      } catch {
        self.error = error.localizedDescription
        review = nil
      }
    }
  }
}
