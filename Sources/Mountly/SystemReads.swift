import MountCore
import SwiftUI

/// The system may be previewing, copying or indexing. A file size is not
/// a progress target for these reads and the destination is unknown.
struct SystemReads: View {
  let name: String
  let meter: ReadActivity
  @State private var sample: ReadActivity.Snapshot?

  private func summary(_ item: ReadActivity.Item) -> String {
    var text = ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)
    if let rate = item.bytesPerSecond {
      text +=
        " · "
        + ByteCountFormatter.string(
          fromByteCount: Int64(min(rate, 1e18)), countStyle: .file) + "/s"
    }
    return text
  }
  func card(_ sample: ReadActivity.Snapshot) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Label(name, systemImage: "externaldrive").lineLimit(1)
        Spacer()
        Text(summary(sample.total)).monospacedDigit().fixedSize()
      }.font(.subheadline.bold())
      Text(L("Leituras recentes do macOS")).font(.caption.weight(.medium))
      ForEach(sample.items.prefix(3)) { item in
        HStack {
          Text(item.path).lineLimit(1).truncationMode(.middle).help(item.path)
          Spacer()
          Text(summary(item)).monospacedDigit().fixedSize()
        }.font(.caption)
      }
      Text(L("Inclui prévias e releituras. Confira o andamento da cópia no Finder."))
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    .padding(9).background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
    .padding(.bottom, 6)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if let sample {
        card(sample)
          .task(id: sample.total.last) {
            // Finish the last throttled update, then clear the rate and the
            // card at their deadlines. New reads supersede these deadlines.
            for delay in [Duration.milliseconds(270), .seconds(2), .seconds(6)] {
              do {
                try await Task.sleep(until: sample.total.last + delay, clock: .continuous)
              } catch { return }
              guard !Task.isCancelled else { return }
              self.sample = meter.snapshot()
            }
          }
      }
    }.task(id: ObjectIdentifier(meter)) {
      sample = nil
      for await _ in meter.events() {
        if Task.isCancelled { return }
        sample = meter.snapshot()
      }
    }
  }
}
