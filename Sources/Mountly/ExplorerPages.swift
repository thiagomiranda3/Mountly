import Combine
import Foundation
import MountCore

/// Each cursor was issued for exactly one listing session. Discard it on
/// path changes and wait for Refresh instead of fetching while idle.
@MainActor final class ExplorerPages: ObservableObject {
  struct Request: Equatable {
    let path: String
    let cursors: [String]
    let session: UInt64?
    let id = UUID()
  }

  @Published private(set) var request = Request(path: "", cursors: [""], session: nil)
  @Published private(set) var result: BrowsePage?
  @Published private(set) var error: String?
  private var observation: UUID?

  func open(_ storage: Storage, in model: Manager) {
    guard observation == nil else { return }
    observation = model.beginOpening(storage) { [weak self] in self?.expire() }
    visit(request.path, session: storage.sessionGeneration)
  }

  func close(_ storage: Storage, in model: Manager) {
    guard let observation else { return }
    self.observation = nil
    model.endOpening(observation)
    visit(request.path, session: nil)
    storage.resetSession()
  }

  private func visit(_ path: String, cursors: [String] = [""], session: UInt64?) {
    result = nil
    error = nil
    request = Request(path: path, cursors: cursors, session: session)
  }

  private func expire() {
    visit(request.path, session: nil)
    error = L("A sessão mudou. Atualize a pasta para continuar.")
  }

  func refresh(_ storage: Storage) {
    guard observation != nil else { return }
    storage.refresh()
    visit(request.path, session: storage.sessionGeneration)
  }

  func enter(_ folder: String) {
    guard let session = request.session,
      result?.items.contains(where: { $0.directory && $0.name == folder }) == true
    else { return }
    visit(request.path.appendingRemote(folder), session: session)
  }

  func up() {
    guard let session = request.session, !request.path.isEmpty else { return }
    visit(request.path.remoteParent, session: session)
  }

  func previous() {
    guard let session = request.session, request.cursors.count > 1 else { return }
    visit(request.path, cursors: Array(request.cursors.dropLast()), session: session)
  }

  func next() {
    guard let session = request.session, let cursor = result?.next else { return }
    visit(request.path, cursors: request.cursors + [cursor], session: session)
  }

  func canChoose(_ candidate: Request, in storage: Storage) -> Bool {
    candidate == request && candidate.session == storage.sessionGeneration
      && result != nil && !candidate.path.isEmpty && error == nil
  }

  func failed(_ issue: Error, for candidate: Request) {
    guard request == candidate, !Task.isCancelled else { return }
    result = nil
    error = issue.localizedDescription
  }

  func load(_ candidate: Request, from storage: Storage) async {
    guard !Task.isCancelled, candidate == request, let session = candidate.session else { return }
    do {
      let page = try await storage.browse(
        candidate.path, cursor: candidate.cursors.last ?? "", session: session)
      try Task.checkCancellation()
      guard request == candidate else { return }
      try storage.checkReadSession(session)
      if let next = page.next, candidate.cursors.contains(next) {
        throw Failure(L("Página repetida."))
      }
      result = page
    } catch {
      failed(error, for: candidate)
    }
  }
}
