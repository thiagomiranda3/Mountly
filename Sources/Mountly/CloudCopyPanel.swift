import MountCore
import SwiftUI

struct CloudCopyPanel<Content: View, Actions: View>: View {
  @ObservedObject var flow: CloudCopyWindow
  let title: String
  let changeFile: (() -> Void)?
  @ViewBuilder var content: () -> Content
  @ViewBuilder var actions: () -> Actions

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 12) {
        Image(systemName: "cloud").font(.title).foregroundStyle(.tint)
        VStack(alignment: .leading, spacing: 3) {
          Text(title).font(.headline)
          Text(flow.address.isEmpty ? flow.connection.name : flow.address)
            .lineLimit(2).truncationMode(.middle).foregroundStyle(.secondary).privacySensitive()
        }
        Spacer()
        if !flow.detached, flow.canBrowseHistory, flow.history == nil {
          CloudCopyHistoryButton(flow: flow)
        } else {
          Text(L("Experimental")).font(.caption).foregroundStyle(.secondary)
        }
      }
      Divider()
      Group {
        if flow.detached {
          Label(L("Volume ejetado"), systemImage: "eject.fill").font(.headline)
          if !flow.working && !flow.showsOutcome {
            Text(L("Esta janela não pode mais iniciar cópias. Feche-a e monte o volume novamente."))
              .font(.callout).fixedSize(horizontal: false, vertical: true)
          }
        } else if let file = flow.selection {
          HStack(spacing: 9) {
            Image(systemName: "doc")
            Text(file.name).lineLimit(2).truncationMode(.middle).privacySensitive()
            Spacer()
            Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
              .foregroundStyle(.secondary)
            if let changeFile {
              Button(L("Trocar…"), action: changeFile)
            }
          }
        }
        if flow.detached {
          if flow.showsOutcome { content() }
        } else if let history = flow.history {
          CloudCopyHistoryView(flow: flow, history: history)
        } else {
          content()
        }
      }.disabled(flow.working)
      if !flow.issue.isEmpty {
        Text(flow.issue).foregroundStyle(.red).font(.callout).fixedSize(
          horizontal: false, vertical: true)
      }
      Spacer(minLength: 0)
      if flow.working {
        HStack {
          if let progress = flow.fraction {
            ProgressView(value: progress).frame(width: 76).accessibilityLabel(flow.activity)
            Text(progress, format: .percent.precision(.fractionLength(0)).rounded(rule: .down))
              .monospacedDigit().font(.caption).frame(width: 40, alignment: .trailing)
              .accessibilityHidden(true)
          } else {
            ProgressView().controlSize(.small)
          }
          Text(flow.activity).font(.callout).lineLimit(2)
          Spacer()
          Button(L("Cancelar")) { flow.stop() }.disabled(flow.stopping)
        }
      } else if flow.detached {
        Button(L("Fechar")) { flow.window.performClose(nil) }.keyboardShortcut(.cancelAction)
      } else if let history = flow.history {
        CloudCopyHistoryActions(flow: flow, history: history)
      } else {
        actions()
      }
    }
    .padding(22)
    .frame(
      minWidth: 500, idealWidth: 510, maxWidth: .infinity, minHeight: 440, alignment: .topLeading)
  }
}
