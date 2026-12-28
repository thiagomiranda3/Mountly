import MountCore
import SwiftUI

struct S3HistoryView: View {
  @ObservedObject var model: Manager
  let storage: Storage
  let initialPath: String
  let close: () -> Void
  @State private var cursor = [S3Cursor]()
  @State private var page: S3History?
  @State private var failure: String?
  @State private var reload = 0
  var body: some View {
    VStack(alignment: .leading, spacing: 9) {
      HStack {
        icon("chevron.backward", L("Voltar"), close)
        Text(L("Versões no S3")).font(.headline)
        Spacer()
        icon("arrow.clockwise", L("Atualizar pasta")) {
          cursor.removeAll()
          reload += 1
        }
      }
      Text("/" + initialPath).lineLimit(2).truncationMode(.middle).help(initialPath)
      Text(L("Baixe uma versão para um arquivo local novo. A versão atual é preservada."))
        .font(.caption).foregroundStyle(.secondary)
      if let failure {
        Text(failure).foregroundStyle(.orange)
      } else if let page {
        if page.versions.isEmpty { Text(L("Nenhuma versão disponível para este caminho.")) }
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 8) {
            ForEach(page.versions) { item in
              HStack {
                Image(systemName: item.deleted ? "trash" : "doc")
                VStack(alignment: .leading, spacing: 3) {
                  Text(item.entry.modified.formatted(date: .numeric, time: .standard))
                    .font(.callout).monospacedDigit()
                  HStack {
                    if item.latest { Text(L("Atual")).foregroundStyle(.teal) }
                    if item.deleted {
                      Text(L("Marcador de exclusão"))
                    } else {
                      Text(
                        ByteCountFormatter.string(fromByteCount: item.entry.size, countStyle: .file)
                      )
                    }
                    Text(item.id).lineLimit(1).truncationMode(.middle).help(item.id)
                  }.font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if item.downloadable {
                  icon("arrow.down.to.line", L("Salvar cópia")) {
                    model.copyOffline(storage.profile.id, source: initialPath, version: item)
                  }.disabled(
                    model.copies[storage.profile.id] != nil
                      || model.working[storage.profile.id] != nil)
                }
              }
              Divider()
            }
          }
        }.frame(height: 222).id(cursor)
        HStack {
          Button(L("Anterior")) {
            cursor.removeLast()
            reload += 1
          }.disabled(cursor.isEmpty)
          Spacer()
          Text(String(cursor.count + 1))
          Spacer()
          Button(L("Próxima")) {
            if let token = page.next {
              cursor.append(token)
              reload += 1
            }
          }.disabled(page.next == nil)
        }.controlSize(.small)
      } else {
        ProgressView().controlSize(.small)
      }
    }.task(id: reload) {
      page = nil
      failure = nil
      do {
        let result = try await storage.history(initialPath, after: cursor.last)
        try Task.checkCancellation()
        if let token = result.next, cursor.contains(token) { throw Failure(L("Página repetida.")) }
        page = result
      } catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }
  }
}
