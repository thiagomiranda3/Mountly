import Foundation

/// Used only inside one checked two-destination operation. Neither a session
/// nor a version token can be carried over to a different Storage.
struct PairedSource: Sendable {
  let owner: Storage
  let path: String
  let entry: Entry
  let session: UInt64
  let gate: PairGate?
  let index: Int
  let initialSequence: UInt64
}

/// Start the shared GET only when a destination has opened its private
/// checkpoint and is ready to drain. Publishing a callback or waiting for a
/// paused reader must not hold a server's read lock before the first byte.
actor PairGate {
  // One reader may be writing or syncing a checkpoint while its peer is
  // draining a bounded pipe. Keep unrelated synchronous Swift work out of
  // the timing that decides when a reader must resume over the network.
  static let transfers = DispatchQueue(
    label: "Mountly.copies", qos: .utility, attributes: .concurrent,
    autoreleaseFrequency: .workItem)
  private var opening: Task<[StreamTicket?], Error>?
  private var finished = Set<Int>()
  private var preparing: Task<Void, Never>?

  func claim(_ reader: PairedSource) async throws -> StreamTicket? {
    if opening == nil {
      guard finished.isEmpty else { return nil }
      // A checkpoint can finish on one destination several scheduler
      // turns before the other. Let the second reader release the first
      // immediately. Bound this wait if the other is paused or on slow I/O.
      // This wait holds neither the network transport nor a read buffer.
      let ready = Task<Void, Never>(executorPreference: Self.transfers) {
        try? await Task.sleep(for: .milliseconds(150))
      }
      preparing = ready
      opening = Task(executorPreference: Self.transfers) {
        await ready.value
        let companion = CompanionStream()
        let first = try await reader.owner.openStream(
          reader.path, entry: reader.entry, range: 0..<reader.entry.size,
          session: reader.session, companion: companion)
        return [first, companion.take()]
      }
    } else {
      preparing?.cancel()
      preparing = nil
    }
    guard let opening else { return nil }
    let tickets = try await opening.value
    for index in finished { tickets[index]?.cancel() }
    return tickets[reader.index]
  }

  func finish(_ index: Int) async {
    finished.insert(index)
    preparing?.cancel()
    preparing = nil
    if let opening, let tickets = try? await opening.value { tickets[index]?.cancel() }
  }
}

package struct CopyDestination: Sendable {
  package let url: URL
  package let control: DownloadControl
  let approval: CopyApproval?
  package init(
    _ url: URL, control: DownloadControl = DownloadControl(), approval: CopyApproval? = nil
  ) {
    self.url = url
    self.approval = approval
    self.control = control
  }
}

package enum CopyResult: Sendable, Equatable {
  case saved
  case cancelled
  case failed(String)
}

extension Storage {
  /// Every participant has its own checkpoint, digest, fresh final stat and
  /// exclusive rename. A late/slow participant falls back to version-checked
  /// reads. It may increase traffic, never fill a gap from another version.
  @concurrent package func downloadPair(
    _ path: String, entry: Entry, first: CopyDestination, second: CopyDestination,
    progress: @Sendable @escaping (_ index: Int, _ done: Int64, _ total: Int64) async -> Void,
    completed: @Sendable @escaping (_ index: Int, _ outcome: CopyResult) async -> Void = { _, _ in }
  ) async throws -> [CopyResult] {
    guard profile.kind.web, entry.versioned, !entry.directory, entry.size >= 0,
      !path.isEmpty, try pathParts(path).joined(separator: "/").utf8.elementsEqual(path.utf8),
      first.control !== second.control, first.url.isFileURL, second.url.isFileURL,
      first.url.resolvingSymlinksInPath().standardizedFileURL.path
        != second.url.resolvingSymlinksInPath().standardizedFileURL.path
    else {
      throw Failure(L("Escolha dois destinos diferentes e uma origem com versão verificável."))
    }
    let generation = sessionGeneration
    try first.approval?.validate(self, first.url)
    try second.approval?.validate(self, second.url)
    let resolved = try await resolvedFile(path, fresh: true)
    guard resolved.entry.matchesExactly(entry) else {
      throw Failure(L("Arquivo modificado durante a cópia."), 412)
    }
    let path = resolved.path
    try checkReadSession(generation)
    let endpoints = [first, second]
    let clean = endpoints.allSatisfy {
      !$0.control.suspended && !FileManager.default.fileExists(atPath: $0.url.path)
        && !FileManager.default.fileExists(atPath: CopyCheckpoint.folder(for: $0.url).path)
    }
    // Reserve a bounded allowance for companion buffering, including a reader
    // falling behind. Without room the existing range reader still works.
    let paired = entry.size > 0 && reserveParallelRead()
    defer { if paired { releaseParallelRead() } }
    let gate = paired && clean ? PairGate() : nil
    // Either consumer can start the GET before its peer opens the local
    // file. Capture both pause sequences before scheduling either task.
    let initial = endpoints.map { $0.control.pauseSequence }
    return await withTaskGroup(of: (Int, CopyResult).self) { group in
      var results = [CopyResult](repeating: .cancelled, count: 2)
      let order = first.control.suspended && !second.control.suspended ? [1, 0] : [0, 1]
      for i in order {
        let dest = endpoints[i]
        let source = PairedSource(
          owner: self, path: path, entry: entry, session: generation, gate: gate, index: i,
          initialSequence: initial[i])
        group.addTask(executorPreference: PairGate.transfers) {
          let outcome: CopyResult
          do {
            let digest = try await self.download(
              path, to: dest.url, control: dest.control, batchEntry: nil, verifiedCopy: true,
              captureOriginalHash: self.fileHistory.enabled, shared: source, approval: dest.approval
            ) { done, total in await progress(i, done, total) }
            self.fileHistory.record(
              .download, .local, path: path, version: digest?.base64EncodedString())
            outcome = .saved
          } catch is CancellationError {
            self.fileHistory.record(.download, .cancelled, path: path)
            outcome = .cancelled
          } catch {
            self.fileHistory.record(.download, .needsReview, path: path)
            outcome = .failed(error.localizedDescription)
          }
          await gate?.finish(i)
          await completed(i, outcome)
          return (i, outcome)
        }
        if !paired, let (index, result) = await group.next() {
          // Pressure or an explicit small budget. Finish this destination
          // before allocating another set of checkpoint and reader buffers.
          results[index] = result
        }
      }
      for await (index, result) in group { results[index] = result }
      return results
    }
  }
}
