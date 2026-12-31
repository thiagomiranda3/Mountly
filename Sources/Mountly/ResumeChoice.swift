import AppKit
import MountCore
import SwiftUI

struct ResumeOffer: Sendable {
  enum Answer { case cancel, resume, chooseAnotherName }
  let file: URL
  let state: State
  enum State: Sendable {
    case file(saved: Int64, total: Int64, tail: Int64)
    case folder(records: Int, incomplete: Bool)
    case unavailable(isFolder: Bool)
  }

  var title: String {
    switch state {
    case .file: L("Retomar a cópia?")
    case .folder: L("Retomar a pasta?")
    case .unavailable: L("Cópia parcial indisponível")
    }
  }

  var canResume: Bool {
    if case .unavailable = state { return false }
    return true
  }

  private var isFolder: Bool {
    switch state {
    case .folder: true
    case .file: false
    case .unavailable(let folder): folder
    }
  }

  var alternative: String {
    let name = file.lastPathComponent as NSString
    let suffix = isFolder ? "" : name.pathExtension
    let label = L("nova cópia")
    let ending = " - " + label + (suffix.isEmpty ? "" : "." + suffix)
    var stem = isFolder ? file.lastPathComponent : name.deletingPathExtension
    while !stem.isEmpty, stem.utf8.count + ending.utf8.count > 255 {
      stem.removeLast()
    }
    if stem.isEmpty {
      let fallback = label + (suffix.isEmpty ? "" : "." + suffix)
      return validComponent(fallback) ? fallback : label
    }
    return stem + ending
  }
}

struct ResumeChoiceView: View {
  let offer: ResumeOffer
  let answer: (ResumeOffer.Answer) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text(offer.title)
        .font(.title2.bold())
      VStack(alignment: .leading, spacing: 3) {
        Text(verbatim: offer.file.lastPathComponent).fontWeight(.medium)
          .lineLimit(2).truncationMode(.middle)
        Text(verbatim: offer.file.deletingLastPathComponent().path)
          .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
          .help(offer.file.deletingLastPathComponent().path)
      }.textSelection(.enabled).privacySensitive()
      switch offer.state {
      case .file(let saved, let total, let tail):
        VStack(spacing: 6) {
          ProgressView(value: Double(saved), total: max(1, Double(total)))
          HStack {
            Text(L("Registrado") + " · " + StoredOriginals.formattedSize(saved))
            Spacer()
            Text(L("Total") + " · " + StoredOriginals.formattedSize(total))
          }.font(.caption).monospacedDigit()
        }
        Text(
          L(
            "Ao retomar, o Mountly confere os dados salvos e a versão no servidor antes de continuar. Escolha outro nome para começar do zero e manter a cópia parcial."
          ))
        if tail > 0 {
          Text(
            StoredOriginals.formattedSize(tail) + " "
              + L("além do ponto registrado. Essa parte será baixada de novo.")
          )
          .foregroundStyle(.secondary).font(.callout)
        }
      case .folder(let records, let incomplete):
        Text(L("Registros completos") + " · " + records.formatted()).monospacedDigit()
        if incomplete {
          Text(L("O último registro está incompleto. O Mountly vai conferir esse item de novo."))
            .foregroundStyle(.secondary).font(.callout)
        }
        Text(
          L(
            "Antes de continuar, o Mountly confere a lista de origem e os arquivos salvos. Escolha outro nome para começar do zero e manter a pasta parcial."
          ))
      case .unavailable:
        Text(
          L(
            "O ponto de retomada está em uso ou não corresponde a esta cópia. Escolha outro nome para salvar o arquivo e preservar os dados existentes."
          ))
      }
      HStack {
        Button(L("Cancelar")) { answer(.cancel) }.keyboardShortcut(.cancelAction)
        Spacer()
        if offer.canResume {
          Button(L("Outro nome…")) { answer(.chooseAnotherName) }
          Button(L("Retomar")) { answer(.resume) }.keyboardShortcut(.defaultAction)
        } else {
          Button(L("Outro nome…")) { answer(.chooseAnotherName) }.keyboardShortcut(.defaultAction)
        }
      }
    }.padding(20).frame(width: 400)
      .fixedSize(horizontal: false, vertical: true)
  }
}

/// Use the same per-volume lifetime and cancellation as a save panel.
/// Other windows and volumes remain available during this decision.
@MainActor final class ResumeChoicePanel: NSObject, NSWindowDelegate, MountFilePanel {
  private let window = NSPanel(
    contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
  private let offer: ResumeOffer
  private var reply: CheckedContinuation<URL?, Never>?
  private(set) var answer: ResumeOffer.Answer = .cancel

  #if DEBUG
    var onPresentation: ((NSPanel, (ResumeOffer.Answer) -> Void) -> Void)?
  #endif

  init(_ offer: ResumeOffer) {
    self.offer = offer
    super.init()
    window.title = L("Salvar cópia offline…")
    window.isReleasedWhenClosed = false
    window.delegate = self
  }

  func selectedURL() async -> URL? {
    guard !Task.isCancelled, reply == nil else { return nil }
    return await withCheckedContinuation {
      reply = $0
      let host = NSHostingView(
        rootView: ResumeChoiceView(offer: offer) { [weak self] choice in
          self?.finish(choice)
        })
      window.contentView = host
      window.setContentSize(host.fittingSize)
      #if DEBUG
        if let onPresentation {
          onPresentation(window) { self.finish($0) }
          return
        }
      #endif
      window.center()
      focusPanel()
    }
  }

  func focusPanel() {
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }

  func cancelPanel() { finish(.cancel) }

  func windowWillClose(_ notification: Notification) { finish(.cancel, closing: true) }

  private func finish(_ result: ResumeOffer.Answer, closing: Bool = false) {
    guard let reply else { return }
    self.reply = nil
    answer = result
    if !closing { window.close() }
    window.contentView = nil
    reply.resume(returning: result == .resume ? offer.file : nil)
  }
}

extension Manager {
  /// Resolve the remote spelling once. Even after a panel changes focus,
  /// a later mount or a connection reset cannot inherit this decision.
  func reviewCopyDestination(
    _ origin: CopyOrigin, path: String, destination: URL, isFolder: Bool,
    ask: @MainActor (ResumeOffer) async throws -> ResumeOffer.Answer,
    choose: @MainActor (ResumeOffer) async throws -> URL?
  ) async throws -> (file: URL, approval: CopyApproval)? {
    var candidate = destination
    while true {
      try origin.requireAvailable(self)
      let proposed = try await origin.approve(self, file: candidate, freeName: true)
      let review = try await proposed.reviewCheckpoint(for: path, isFolder: isFolder)
      try origin.requireAvailable(self)
      let offer: ResumeOffer
      switch review {
      case .fresh(let approval): return (candidate, approval)
      case .partial(_, let saved, let total, let tail):
        offer = ResumeOffer(
          file: candidate, state: .file(saved: saved, total: total, tail: tail))
      case .batch(_, let records, let incomplete):
        offer = ResumeOffer(
          file: candidate, state: .folder(records: records, incomplete: incomplete))
      case .unavailable:
        offer = ResumeOffer(file: candidate, state: .unavailable(isFolder: isFolder))
      }
      let result = try await ask(offer)
      try origin.requireAvailable(self)
      switch result {
      case .cancel: return nil
      case .resume:
        switch review {
        case .partial(let approval, _, _, _), .batch(let approval, _, _):
          return (candidate, approval)
        default: throw Failure(L("Cópia parcial indisponível"))
        }
      case .chooseAnotherName:
        guard let file = try await choose(offer) else { return nil }
        candidate = file
      }
    }
  }
}
