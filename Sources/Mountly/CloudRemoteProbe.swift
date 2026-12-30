#if DEBUG
  import MountCore
  import SwiftUI

  /// Exercise the actual field's task and state with a private, inert loader.
  @MainActor final class CloudRemoteProbe {
    private struct Sample: View {
      let probe: CloudRemoteProbe
      @State var draft = "Conta atual"
      @State var request: UUID?
      var body: some View {
        CloudRemoteField(provider: .drive, name: $draft, request: $request, probe: probe)
          .padding(12).background(Color(nsColor: .windowBackgroundColor))
      }
    }

    static let samples = [
      "Arquivos", "Conta atual", "Fotos de família", "Nuvem 2", "Nuvem 3", "Trabalho", "Vídeos",
    ]
    var name: Binding<String>?
    var results: Binding<[String]?>?
    var request: Binding<UUID?>?
    var show: ((Bool) -> Void)?
    var select: ((String, UUID) -> Void)?
    private var starts = 0
    private var cancelled = false

    func fetch(_ provider: Provider) async throws -> [String] {
      guard provider == .drive else { throw Failure("Unexpected provider") }
      starts += 1
      if starts == 1 {
        do { try await Task.sleep(for: .seconds(5)) } catch { cancelled = Task.isCancelled }
        // Simulate an old helper which ignores cancellation and returns data.
        return ["Resposta antiga"]
      }
      return Self.samples
    }

    private func wait(_ done: () -> Bool) async throws {
      for _ in 0..<150 {
        if done() { return }
        try await Task.sleep(for: .milliseconds(15))
      }
      throw Failure("Remote picker did not settle")
    }

    static func exercise() async throws {
      for width in [CGFloat(305), 338] {
        let probe = CloudRemoteProbe()
        let host = NSHostingView(rootView: Sample(probe: probe).frame(width: width))
        let panel = NSPanel(
          contentRect: NSRect(x: 0, y: 0, width: width, height: 350),
          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer {
          probe.show = nil
          probe.select = nil
          probe.results = nil
          probe.request = nil
          probe.name = nil
          panel.close()
        }
        panel.contentView = host
        host.layoutSubtreeIfNeeded()
        try await probe.wait { probe.show != nil }
        guard probe.starts == 0, let name = probe.name, name.wrappedValue == "Conta atual" else {
          throw Failure("Opening the field must not query or change the remote")
        }
        probe.show?(true)
        try await probe.wait { probe.starts == 1 }
        guard let old = probe.request?.wrappedValue else { throw Failure("Missing request") }
        name.wrappedValue = "Manual"
        try await probe.wait { probe.cancelled && probe.request?.wrappedValue == nil }
        guard probe.results?.wrappedValue == nil else { throw Failure("Displayed stale names") }
        probe.show?(true)
        try await probe.wait { probe.results?.wrappedValue == samples }
        try await Task.sleep(for: .milliseconds(90))
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        guard abs(size.width - width) < 1, size.height < 350, size.height > 130,
          let current = probe.request?.wrappedValue, current != old
        else { throw Failure("Unexpected remote list geometry or stale token") }
        try savePreview(host, name: width == 305 ? "remotes-compact" : "remotes")
        probe.select?("Arquivos", old)
        probe.select?("Unknown", current)
        guard name.wrappedValue == "Manual" else {
          throw Failure("Late selection replaced manual input")
        }
        probe.select?("Fotos de família", current)
        try await probe.wait { probe.request?.wrappedValue == nil }
        guard name.wrappedValue == "Fotos de família", probe.results?.wrappedValue == nil,
          probe.starts == 2
        else { throw Failure("Selection was lost or another helper started") }
        print(
          "PASS local cloud picker idle, cancel, retry, late result and selection", width,
          size.height)
      }
    }
  }
#endif
