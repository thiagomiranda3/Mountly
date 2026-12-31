import MountCore
import SwiftUI

/// A Finder locator independent of the Keychain, mount state and network.
/// A UUID can refer to multiple past targets. Local checks never authorize remote access.
struct ReceiptArchiveView: View {
  let profiles: [Summary]
  var mounts: @MainActor () -> [URL] = { [] }
  @State var comparison = ReceiptComparison()
  @State var source: ReceiptSection = .cloud
  @Environment(\.dismiss) private var dismiss
  @State var archive: BatchReceipts.Archive?
  @State var folder: BatchReceipts.ArchiveFolder?
  @State var page: BatchReceipts.HistoryPage?
  @State private var index = 0
  @State var folderIndex = 0
  @State private var generation = 0
  @State private var issue: String?
  @State private var locating = false

  private func show(_ selected: BatchReceipts.ArchiveFolder?, at position: Int = 0) {
    comparison.clear()
    if selected == nil { archive = nil }
    folder = selected
    page = nil
    issue = nil
    index = position
    generation &+= 1
  }

  private func locate(_ item: BatchReceipts.Summary? = nil) {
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
        if folder != nil {
          icon("chevron.backward", L("Voltar")) {
            if comparison.report != nil { comparison.clear() } else { show(nil) }
          }
        }
        Label(L("Registros neste Mac"), systemImage: "folder")
          .font(.title3.bold())
        Spacer()
        if let folder {
          Text(verbatim: String(folder.id.uuidString.prefix(8)))
            .font(.callout.monospaced()).foregroundStyle(.secondary).help(folder.id.uuidString)
        }
        icon("arrow.clockwise", L("Atualizar")) { show(folder, at: index) }
      }
      Picker(
        L("Tipo de registro"),
        selection: Binding(
          get: { source },
          set: { category in
            guard source != category else { return }
            source = category
            folderIndex = 0
            show(nil)
          }
        )
      ) {
        ForEach(ReceiptSection.allCases, id: \.self) { area in
          Text(area.title).tag(area)
        }
      }.pickerStyle(.menu).fixedSize()
      Text(source.explanation)
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      Group {
        if let folder {
          if let report = comparison.report {
            ReceiptComparisonView(
              report: report, clear: comparison.clear,
              another: { comparison.start(report.item, in: folder, mounts: mounts) })
          } else if let page {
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
    .onDisappear {
      generation &+= 1
      comparison.clear()
    }
    .task(id: revision) {
      do {
        if let folder, page == nil {
          let result = try await folder.history(index: index)
          try Task.checkCancellation()
          if revision == generation { page = result }
        } else if archive == nil {
          let result = try await BatchReceipts.archive(base: source.root)
          try Task.checkCancellation()
          if revision == generation { archive = result }
        }
      } catch is CancellationError {
      } catch {
        if revision == generation && !Task.isCancelled { issue = error.localizedDescription }
      }
    }
  }

  @ViewBuilder private func folders(_ archive: BatchReceipts.Archive) -> some View {
    if archive.folders.isEmpty {
      ContentUnavailableView(L("Nenhum registro para revisar."), systemImage: "folder")
    } else {
      let limit = 4
      let current = min(folderIndex, (archive.folders.count - 1) / limit)
      let slice = archive.folders.dropFirst(current * limit).prefix(limit)
      VStack(alignment: .leading, spacing: 6) {
        ForEach(slice) { group in
          HStack(spacing: 10) {
            Image(systemName: "folder").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
              if let saved = profiles.first(where: { $0.id == group.id && source.matches($0.kind) })
              {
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
            Button(L("Ver registros")) { show(group) }.controlSize(.small)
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
    _ page: BatchReceipts.HistoryPage, folder: BatchReceipts.ArchiveFolder
  ) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      if page.records.isEmpty {
        ContentUnavailableView(L("Nenhum registro para revisar."), systemImage: "folder")
      } else {
        ForEach(page.records) { item in
          HStack(spacing: 10) {
            Text(item.date.formatted(date: .numeric, time: .standard))
              .monospacedDigit().lineLimit(1)
              .help(item.date.formatted(date: .complete, time: .standard))
            if item.recognized {
              Text(verbatim: String(item.id.lastPathComponent.prefix(8)))
                .font(.caption.monospaced()).foregroundStyle(.secondary).help(
                  item.id.lastPathComponent)
            }
            Spacer()
            if item.recognized {
              if source == .cloud {
                Button(L("Comparar…")) { comparison.start(item, in: folder, mounts: mounts) }
                  .disabled(comparison.work != nil)
                  .help(L("Comparar com um arquivo deste Mac, sem consultar a nuvem."))
              }
              Button(L("Mostrar no Finder")) { locate(item) }
            } else {
              Text(L("Registro incompleto.")).foregroundStyle(.orange).font(.caption)
            }
          }.controlSize(.small)
          if item.id != page.records.last?.id { Divider() }
        }
        Spacer(minLength: 0)
        if page.total > BatchReceipts.HistoryPage.limit {
          RecoveryPageControls(
            index: page.index, total: page.total, limit: BatchReceipts.HistoryPage.limit,
            count: page.records.count, select: { show(folder, at: $0) })
        }
      }
    }.padding(12).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 9))
  }
}

enum ReceiptSection: CaseIterable, Hashable {
  case cloud, publications, duplicates, renames, davDuplicates, s3Renames

  var title: String {
    switch self {
    case .cloud: L("Nuvem")
    case .publications: L("Envios S3")
    case .duplicates: L("Duplicações S3")
    case .renames: L("Renomeações WebDAV")
    case .s3Renames: L("Renomeações S3")
    case .davDuplicates: L("Duplicações WebDAV")
    }
  }

  var root: URL {
    switch self {
    case .cloud: CloudCopyRecord.root
    case .publications: S3BatchRecord.root
    case .duplicates: BatchNameOperation.duplicateS3.root
    case .renames: BatchNameOperation.renameDAV.root
    case .s3Renames: BatchNameOperation.renameS3.root
    case .davDuplicates: BatchNameOperation.duplicateDAV.root
    }
  }

  func matches(_ kind: Provider) -> Bool {
    switch self {
    case .cloud: kind == .drive || kind == .onedrive || kind == .dropbox
    case .publications, .duplicates, .s3Renames: kind == .s3
    case .renames, .davDuplicates: kind == .dav
    }
  }

  var explanation: String {
    switch self {
    case .cloud:
      L(
        "Localize tentativas no Dropbox, no Google Drive e no OneDrive. Para conferir o destino, abra Tentativas anteriores na conexão original."
      )
    case .publications:
      L(
        "Cada pasta pode reunir destinos anteriores. Para consultar os recibos, abra Recuperação na conexão com o destino original."
      )
    case .duplicates:
      L(
        "Localize as duplicações de objetos no S3. Para verificar o resultado, abra Recuperação → Duplicações na conexão original."
      )
    case .davDuplicates:
      L(
        "Localize as duplicações no WebDAV. Para verificar o resultado, abra Recuperação → Duplicações na conexão original."
      )
    case .s3Renames:
      L("Localize as renomeações no S3. Para conferir ou salvar o original, abra Recuperação → Renomeações na conexão original.")
    case .renames:
      L(
        "Localize as renomeações no WebDAV. Para verificar o resultado, abra Recuperação → Renomeações na conexão original."
      )
    }
  }
}
