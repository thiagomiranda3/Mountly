import MountCore
import SwiftUI

/// A Finder locator independent of the Keychain, mount state and network.
/// A UUID can refer to multiple past buckets, so never show receipts here.
struct S3BatchArchiveView: View {
  let profiles: [Summary]
  @Environment(\.dismiss) private var dismiss
  @State var archive: S3BatchRecord.Archive?
  @State var folder: S3BatchRecord.ArchiveFolder?
  @State var page: S3BatchRecord.HistoryPage?
  @State private var index = 0
  @State var folderIndex = 0
  @State private var generation = 0
  @State private var issue: String?
  @State private var locating = false

  private func show(_ selected: S3BatchRecord.ArchiveFolder?, at position: Int = 0) {
    if selected == nil { archive = nil }
    folder = selected
    page = nil
    issue = nil
    index = position
    generation &+= 1
  }

  private func locate(_ item: S3BatchRecord.Summary? = nil) {
    guard let archive, !locating else { return }
    let revision = generation
    locating = true
    Task { [folder] in
      defer { locating = false }
      do {
        let location: URL
        if let folder {
          location = try await folder.locate(item)
        } else {
          location = try await archive.locate()
        }
        guard revision == generation else { return }
        NSWorkspace.shared.activateFileViewerSelecting([location])
      } catch is CancellationError {
      } catch {
        if revision == generation { issue = error.localizedDescription }
      }
    }
  }

  var body: some View {
    let revision = generation
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 10) {
        if folder != nil { icon("chevron.backward", L("Voltar")) { show(nil) } }
        Label(L("Lotes do S3 neste Mac"), systemImage: "folder")
          .font(.title3.bold())
        Spacer()
        if let folder {
          Text(verbatim: String(folder.id.uuidString.prefix(8)))
            .font(.callout.monospaced()).foregroundStyle(.secondary).help(folder.id.uuidString)
        }
        icon("arrow.clockwise", L("Atualizar")) { show(folder, at: index) }
      }
      Text(
        L(
          "Cada pasta pode reunir destinos anteriores. Para consultar os recibos, abra Recuperação na conexão com o destino original."
        )
      )
      .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      Group {
        if let folder {
          if let page {
            records(page, folder: folder)
          } else if issue == nil {
            ProgressView()
          }
        } else if let archive {
          folders(archive)
        } else if issue == nil {
          ProgressView()
        }
      }.frame(maxWidth: .infinity, minHeight: 235, maxHeight: 235)
      if folder == nil, archive?.unidentified == true {
        Text(L("Há itens que não foi possível identificar. Confira a pasta no Finder."))
          .foregroundStyle(.orange).font(.callout)
      }
      if let issue {
        Text(issue).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
      }
      HStack {
        if let archive, !archive.folders.isEmpty || archive.unidentified {
          Button(L("Mostrar pasta no Finder")) { locate() }
        }
        Spacer()
        Button(L("Fechar")) { dismiss() }.keyboardShortcut(.cancelAction)
      }
    }
    .padding(20).frame(width: 565)
    .disabled(locating)
    .background(Color(nsColor: .windowBackgroundColor))
    .onDisappear { generation &+= 1 }
    .task(id: revision) {
      do {
        if let folder, page == nil {
          let result = try await folder.history(index: index)
          try Task.checkCancellation()
          if revision == generation { page = result }
        } else if archive == nil {
          let result = try await S3BatchRecord.archive()
          try Task.checkCancellation()
          if revision == generation { archive = result }
        }
      } catch is CancellationError {
      } catch {
        if revision == generation && !Task.isCancelled { issue = error.localizedDescription }
      }
    }
  }

  @ViewBuilder private func folders(_ archive: S3BatchRecord.Archive) -> some View {
    if archive.folders.isEmpty {
      ContentUnavailableView(L("Nenhum lote para revisar."), systemImage: "folder")
    } else {
      let limit = 4
      let current = min(folderIndex, (archive.folders.count - 1) / limit)
      let slice = archive.folders.dropFirst(current * limit).prefix(limit)
      VStack(alignment: .leading, spacing: 6) {
        ForEach(slice) { group in
          HStack(spacing: 10) {
            Image(systemName: "folder").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
              if let saved = profiles.first(where: { $0.id == group.id && $0.kind == .s3 }) {
                Text(verbatim: L("Conexão atual") + " · " + saved.name)
                  .lineLimit(1).truncationMode(.middle).help(saved.name)
              } else {
                Text(L("Sem conexão cadastrada"))
              }
              Text(verbatim: group.id.uuidString)
                .font(.caption.monospaced()).textSelection(.enabled).foregroundStyle(.secondary)
            }
            Spacer()
            Text(group.updated.formatted(date: .numeric, time: .shortened))
              .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Button(L("Ver lotes")) { show(group) }.controlSize(.small)
          }.frame(height: 36)
          if group.id != slice.last?.id { Divider() }
        }
        Spacer(minLength: 0)
        if archive.folders.count > limit {
          RecoveryPageControls(
            index: current, total: archive.folders.count, limit: limit,
            count: slice.count, select: { folderIndex = $0 })
        }
      }.padding(12).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 9))
    }
  }

  @ViewBuilder private func records(
    _ page: S3BatchRecord.HistoryPage, folder: S3BatchRecord.ArchiveFolder
  ) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      if page.records.isEmpty {
        ContentUnavailableView(L("Nenhum lote para revisar."), systemImage: "folder")
      } else {
        ForEach(page.records) { item in
          HStack(spacing: 10) {
            Text(item.date.formatted(date: .abbreviated, time: .standard)).monospacedDigit()
            Text(verbatim: String(item.id.lastPathComponent.prefix(8)))
              .font(.caption.monospaced()).foregroundStyle(.secondary).help(
                item.id.lastPathComponent)
            Spacer()
            if item.recognized {
              Button(L("Mostrar no Finder")) { locate(item) }
            } else {
              Text(L("Registro incompleto.")).foregroundStyle(.orange).font(.caption)
            }
          }
          if item.id != page.records.last?.id { Divider() }
        }
        Spacer(minLength: 0)
        if page.total > S3BatchRecord.HistoryPage.limit {
          RecoveryPageControls(
            index: page.index, total: page.total, limit: S3BatchRecord.HistoryPage.limit,
            count: page.records.count, select: { show(folder, at: $0) })
        }
      }
    }.padding(12).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 9))
  }
}
