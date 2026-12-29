import Foundation

/// Standalone, optimized microbenchmark. No extension, host, network, or volume.
@main struct FinderLoad {
  private static let root = URL(filePath: "/tmp/mountly-indicator-lab", directoryHint: .isDirectory)

  private static func measure(_ name: String, _ count: Int, _ body: () -> Int) {
    var samples = [UInt64]()
    let expected = body()
    precondition(expected > 0)
    for _ in 0..<5 {
      let start = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
      let observed = body()
      let cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) - start
      precondition(observed == expected)
      samples.append(cpu)
    }
    print(
      "FINDER_LOAD", name, "calls", count, "median_ns_per_call",
      samples.sorted()[2] / UInt64(count),
      "result", expected)
  }

  static func main() {
    for (category, prefix, n) in [
      ("short", "Fotos/", 12_000),
      ("unicode", "Documentos/2026/東京/cafe\u{301}/Ação/", 12_000),
      ("deep", String(repeating: "files/diário/", count: 60), 2_000),
      ("long", String(repeating: "c", count: 3900) + "/", 1_000),
    ] {
      let paths = (0..<n).map { "\(prefix)\($0).jpg" }
      measure(category + "_validate", n) {
        paths.count { VisibleItems.valid($0) }
      }
      measure(category + "_scroll", n) {
        var window = IndicatorWindow()
        var cleared = 0
        for path in paths { cleared += window.request(path).count }
        precondition(
          window.count <= VisibleItems.limit && window.retainedPathBytes <= VisibleItems.bytes)
        precondition(window.mark(paths.last!) == FinderMark.none)
        precondition(window.mark(paths.first!) == nil)
        return cleared + window.retainedPathBytes
      }
      let urls = paths.map { root.appendingPathComponent("Storage/" + $0, isDirectory: false) }
      measure(category + "_resolve", n) {
        urls.count { FinderRoots.relative($0, to: root) != nil }
      }
    }
    print("PASS Finder indicators scroll, resolution and validation")
  }
}
