import AppKit
import MountCore
import SwiftUI

struct ResumeOffer: Sendable {
  enum Answer { case cancel, resume, chooseAnotherName }
  let file: URL
  let progress: Progress?

  struct Progress: Sendable {
    let saved: Int64
    let total: Int64
    let tail: Int64
  }

  var alternative: String {
    let name = file.lastPathComponent as NSString
    let suffix = name.pathExtension
    let label = L("nova cópia")
    let ending = " - " + label + (suffix.isEmpty ? "" : "." + suffix)
    var stem = name.deletingPathExtension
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
      Text(offer.progress == nil ? L("Cópia parcial indisponível") : L("Retomar a cópia?"))
        .font(.title2.bold())
      VStack(alignment: .leading, spacing: 3) {
        Text(verbatim: offer.file.lastPathComponent).fontWeight(.medium)
          .lineLimit(2).truncationMode(.middle)
        Text(verbatim: offer.file.deletingLastPathComponent().path)
          .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
          .help(offer.file.deletingLastPathComponent().path)
      }.textSelection(.enabled).privacySensitive()
      if let progress = offer.progress {
        VStack(spacing: 6) {
          ProgressView(value: Double(progress.saved), total: max(1, Double(progress.total)))
          HStack {
            Text(L("Registrado") + " · " + StoredOriginals.formattedSize(progress.saved))
            Spacer()
            Text(L("Total") + " · " + StoredOriginals.formattedSize(progress.total))
          }.font(.caption).monospacedDigit()
        }
        Text(
          L(
            "Ao retomar, o Mountly confere os dados salvos e a versão no servidor antes de continuar. Escolha outro nome para começar do zero e manter a cópia parcial."
          ))
        if progress.tail > 0 {
          Text(
            StoredOriginals.formattedSize(progress.tail) + " "
              + L("além do ponto registrado. Essa parte será baixada de novo.")
          )
          .foregroundStyle(.secondary).font(.callout)
        }
      } else {
        Text(
          L(
            "O ponto de retomada está em uso ou não corresponde a esta cópia. Escolha outro nome para salvar o arquivo e preservar os dados existentes."
          ))
      }
      HStack {
        Button(L("Cancelar")) { answer(.cancel) }.keyboardShortcut(.cancelAction)
        Spacer()
        if offer.progress != nil {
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
  func reviewFileCopy(
    _ origin: CopyOrigin, path: String, destination: URL,
    ask: @MainActor (ResumeOffer) async throws -> ResumeOffer.Answer,
    choose: @MainActor (ResumeOffer) async throws -> URL?
  ) async throws -> (file: URL, approval: CopyApproval)? {
    var candidate = destination
    while true {
      try origin.requireAvailable(self)
      let proposed = try await origin.approve(self, file: candidate, freeName: true)
      let review = try await proposed.reviewCheckpoint(for: path)
      try origin.requireAvailable(self)
      let offer: ResumeOffer
      switch review {
      case .fresh(let approval): return (candidate, approval)
      case .partial(_, let saved, let total, let tail):
        offer = ResumeOffer(
          file: candidate, progress: .init(saved: saved, total: total, tail: tail))
      case .unavailable:
        offer = ResumeOffer(file: candidate, progress: nil)
      }
      let result = try await ask(offer)
      try origin.requireAvailable(self)
      switch result {
      case .cancel: return nil
      case .resume:
        guard case .partial(let approval, _, _, _) = review else {
          throw Failure(L("Cópia parcial indisponível"))
        }
        return (candidate, approval)
      case .chooseAnotherName:
        guard let file = try await choose(offer) else { return nil }
        candidate = file
      }
    }
  }
}
