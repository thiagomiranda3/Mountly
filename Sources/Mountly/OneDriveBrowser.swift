import AppKit
import AuthenticationServices
import MountCore

/// Each attempt has its own callback and continuation. A late reply from
/// a cancelled session can never complete a later login.
@MainActor final class OneDriveBrowser: NSObject, ASWebAuthenticationPresentationContextProviding {
  private let window: NSWindow
  private var session: ASWebAuthenticationSession?
  private var waiting: CheckedContinuation<URL, Error>?

  init(_ window: NSWindow) { self.window = window }

  func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
    window
  }

  private func finish(_ reply: Result<URL, Error>) {
    guard let waiting else { return }
    self.waiting = nil
    session = nil
    waiting.resume(with: reply)
  }

  private static var failed: Failure {
    Failure(
      L(
        "Não foi possível concluir o acesso à Microsoft. Confira o ID do aplicativo e o endereço de retorno."
      ))
  }

  func open(_ address: URL) async throws -> URL {
    try await withTaskCancellationHandler {
      try Task.checkCancellation()
      return try await withCheckedThrowingContinuation { continuation in
        waiting = continuation
        let flow = ASWebAuthenticationSession(
          url: address, callback: .customScheme(OneDriveCopyLogin.scheme)
        ) {
          [weak self] url, error in
          let cancelled = (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
          let valid = error == nil
          Task { @MainActor in
            if cancelled {
              self?.finish(.failure(CancellationError()))
            } else if valid, let url {
              self?.finish(.success(url))
            } else {
              self?.finish(.failure(Self.failed))
            }
          }
        }
        session = flow
        flow.presentationContextProvider = self
        flow.prefersEphemeralWebBrowserSession = true
        if !flow.start() { finish(.failure(Self.failed)) }
      }
    } onCancel: {
      Task { @MainActor in
        self.session?.cancel()
        self.finish(.failure(CancellationError()))
      }
    }
  }
}
