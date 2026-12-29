import Foundation

/// Coalesce UI requests in the same turn. An event during an active scan
/// invalidates just that profile and schedules one more pass. A removed
/// profile must not reappear when the directory read finally returns.
@MainActor package final class PendingCounts {
  package struct Total: Equatable, Sendable {
    package let id: UUID
    package let count: Int?
    package init(_ id: UUID, _ count: Int?) {
      self.id = id
      self.count = count
    }
  }
  typealias Load = @Sendable (Set<UUID>) async -> [Total]
  private let load: Load
  private let update: @MainActor ([Total]) -> Void
  private var requested = Set<UUID>()
  private var reading = Set<UUID>()
  private var job: Task<Void, Never>?

  package convenience init(update: @escaping @MainActor ([Total]) -> Void) {
    self.init(load: Self.inspect, update: update)
  }

  init(load: @escaping Load, update: @escaping @MainActor ([Total]) -> Void) {
    self.load = load
    self.update = update
  }

  package func request(_ ids: Set<UUID>) {
    requested.formUnion(ids)
    guard !requested.isEmpty, job == nil else { return }
    job = Task(priority: .utility) { [weak self] in await self?.drain() }
  }

  package func retain(_ ids: Set<UUID>) {
    requested.formIntersection(ids)
    reading.formIntersection(ids)
  }

  package func isLoading(_ id: UUID) -> Bool {
    requested.contains(id) || reading.contains(id)
  }

  package func wait() async { await job?.value }

  private func drain() async {
    defer { job = nil }
    while !requested.isEmpty {
      reading = requested
      requested = []
      let result = await load(reading)
      let current = result.filter { reading.contains($0.id) && !requested.contains($0.id) }
      reading = []
      if !current.isEmpty { update(current) }
    }
  }

  // Blocking directory calls run outside the main actor and the cooperative
  // pool. At most one such work item per manager, with no idle observer.
  private nonisolated static func inspect(_ ids: Set<UUID>) async -> [Total] {
    await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .utility).async {
        let results = ids.map { id -> Total in
          do { return Total(id, try Journal.displayCount(id)) } catch let failure as Failure
            where failure.status == 412
          {
            // A concurrent directory change invalidates the first scan.
            return Total(id, try? Journal.displayCount(id))
          } catch { return Total(id, nil) }
        }
        continuation.resume(returning: results)
      }
    }
  }
}
