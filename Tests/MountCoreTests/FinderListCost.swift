import Foundation
import Testing

@testable import MountCore

/// Opt in separately. No network, Finder, UI events or mounts.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_FINDER_LIST_COST"] != nil))
func finderListProjectionCost() throws {
  let fm = FileManager.default
  let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
  defer { try? fm.removeItem(at: root) }
  let profile = Profile()
  try Journal.prepareDirectory(for: profile.id, base: root)
  let owner = FinderReservations(profile: profile, root: root)
  let id = UUID()
  let proof = try #require(owner.issue(id, directory: ""))
  let marker = Entry(name: FinderReservations.name(id, proof: proof))
  let check = ProcessInfo.processInfo.environment
  let count = try #require(check["MOUNTLY_FINDER_LIST_COST"].flatMap(Int.init))
  try #require((5_001...200_000).contains(count))
  let rounds = try #require(Int(check["MOUNTLY_FINDER_LIST_ROUNDS"] ?? "60"))
  try #require((1...5000).contains(rounds))
  let reuse = check["MOUNTLY_FINDER_LIST_REUSE"] != "0"
  let files = (0..<count).map { Entry(name: "file-\($0)", size: 100) }
  for signed in [false, true] {
    let items = signed ? [marker] + files : files
    let cache = DirectoryCache()
    let pages = FolderPages(reservations: owner, cache: reuse ? cache : nil)
    _ = cache.insert(items, for: "")
    let start = DispatchTime.now().uptimeNanoseconds
    var bytes = 0
    var first: UInt64 = 0
    var cpu = clock()
    for hit in 0...rounds {
      let shown = pages.visible(items, in: "")
      let position = hit * 997 % count
      let firstIndex = position - position % FolderPages.size
      let name = pages.name(firstIndex, count)
      let slice = try pages.page(name, items: shown)
      let entry = slice[slice.startIndex + position - firstIndex]
      guard entry.name == files[position].name && shown.count == count,
        slice.containsName(files[position].name)
      else {
        Issue.record("Wrong page or name")
        return
      }
      bytes += entry.name.utf8.count
      if hit == 0 {
        cpu = clock()
        first = DispatchTime.now().uptimeNanoseconds
      }
    }
    let elapsed = DispatchTime.now().uptimeNanoseconds - first
    let cpuNanos = Double(clock() - cpu) * 1e9 / Double(CLOCKS_PER_SEC) / Double(rounds)
    var ru = rusage()
    _ = getrusage(RUSAGE_SELF, &ru)
    print(
      "PAGES", count, "signed", signed, "reuse", reuse, "hits", rounds, "first_us",
      (first - start) / 1000,
      "hit_ns", elapsed / UInt64(rounds), "cpu_ns", Int(cpuNanos), "name_bytes", bytes, "peak_rss",
      ru.ru_maxrss)
    withExtendedLifetime(cache) {}
  }
}
