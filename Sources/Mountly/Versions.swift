import Foundation
import MountCore
import SwiftUI

/// Explicit check only. Never fetch or execute code, and never open a URL
/// supplied by release metadata.
struct Versions: View {
  struct Release: Decodable {
    let tag_name: String
    let prerelease: Bool
    let draft: Bool
  }
  @State private var checking = false
  @State private var result = ""
  private let installed =
    Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
  var body: some View {
    Section(L("Atualizações")) {
      HStack {
        Text("Mountly " + installed)
        Spacer()
        Button(checking ? L("Consultando…") : L("Verificar atualizações")) { check() }.disabled(
          checking)
      }
      if !result.isEmpty { Text(result).foregroundStyle(.secondary) }
      Link(
        L("Ver versões no GitHub"),
        destination: URL(string: "https://github.com/thiagomiranda3/Mountly/releases")!)
    }
  }
  private func check() {
    checking = true
    result = ""
    Task {
      defer { checking = false }
      do {
        let url = URL(
          string: "https://api.github.com/repos/thiagomiranda3/Mountly/releases?per_page=20")!
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(
          for: URLRequest(url: url, timeoutInterval: 12))
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 4 << 20 else {
          throw Failure(L("Falha ao consultar o GitHub."))
        }
        let versions = try JSONDecoder().decode([Release].self, from: data)
        let available = versions.filter {
          !$0.draft && !$0.prerelease && $0.tag_name.wholeMatch(of: /v\d+\.\d+\.\d+/) != nil
        }.map { String($0.tag_name.dropFirst()) }.max {
          $0.compare($1, options: .numeric) == .orderedAscending
        }
        if let available {
          result =
            available.compare(installed, options: .numeric) == .orderedDescending
            ? L("Nova versão disponível · ") + available : L("Nenhuma versão estável mais recente.")
        } else {
          result = L("Nenhuma versão estável publicada.")
        }
      } catch { result = error.localizedDescription }
    }
  }
}
