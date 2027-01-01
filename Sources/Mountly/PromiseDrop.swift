import AppKit
import MountCore

/// A receiver can only be asked to write during acceptance of a real drag.
/// The two closures also let the app's hidden tests supply a producer
/// without starting a system drag or using the user's pasteboard.
@MainActor struct PromiseOffer {
  typealias Reader = @Sendable (URL?) -> Void
  let names: () -> [String]
  let receive: (URL, OperationQueue, @escaping Reader) -> Void

  init(_ receiver: NSFilePromiseReceiver) {
    names = { receiver.fileNames }
    receive = { destination, queue, read in
      receiver.receivePromisedFiles(
        atDestination: destination, options: [:], operationQueue: queue
      ) { @Sendable file, error in
        read(error == nil ? file : nil)
      }
    }
  }

  #if DEBUG
    init(
      names: @escaping () -> [String],
      receive: @escaping (URL, OperationQueue, @escaping Reader) -> Void
    ) {
      self.names = names
      self.receive = receive
    }
  #endif
}

@MainActor final class PromiseDrop {
  static let types = NSFilePromiseReceiver.readableDraggedTypes.map {
    NSPasteboard.PasteboardType($0)
  }
  private let offers: [PromiseOffer]
  var count: Int { offers.count }
  private let inbox: PromiseInbox
  private let queue = OperationQueue()
  private let events: AsyncThrowingStream<Void, Error>
  private let delivery: AsyncThrowingStream<Void, Error>.Continuation
  private var started = false
  private var awaiting = false

  /// Inspect types only. Hovering must not request data, create a file or
  /// cause a remote application to start downloading the selection.
  static func count(on board: NSPasteboard, single: Bool) -> Int? {
    guard let items = board.pasteboardItems,
      (1...(single ? 1 : LocalTransferSelection.limit)).contains(items.count),
      items.allSatisfy({ !$0.types.contains(.fileURL) && $0.availableType(from: types) != nil })
    else { return nil }
    return items.count
  }

  convenience init(drag: any NSDraggingInfo, view: NSView, single: Bool) throws {
    let board = drag.draggingPasteboard
    let generation = board.changeCount
    guard let count = Self.count(on: board, single: single) else { throw PromiseInbox.incomplete }
    var offers = [PromiseOffer]()
    drag.enumerateDraggingItems(
      options: [], for: view,
      classes: [NSFilePromiseReceiver.self], searchOptions: [:]
    ) { item, index, stop in
      guard index == offers.count, let receiver = item.item as? NSFilePromiseReceiver,
        receiver.fileTypes.count == 1
      else {
        stop.pointee = true
        return
      }
      offers.append(PromiseOffer(receiver))
    }
    guard offers.count == count, board.changeCount == generation else {
      throw PromiseInbox.incomplete
    }
    try self.init(offers: offers)
  }

  init(offers: [PromiseOffer]) throws {
    self.offers = offers
    inbox = try PromiseInbox(count: offers.count)
    (events, delivery) = AsyncThrowingStream.makeStream(
      bufferingPolicy: .bufferingOldest(offers.count))
    queue.maxConcurrentOperationCount = 2
    queue.qualityOfService = .utility
  }

  /// Call synchronously in performDragOperation, only once the destination
  /// has accepted this selection for review. All receivers share one folder.
  func start() {
    guard !started else { return }
    started = true
    for (index, offer) in offers.enumerated() {
      offer.receive(inbox.folder, queue) { [inbox, delivery] file in
        do {
          try inbox.received(file, index: index)
          delivery.yield(())
        } catch {
          delivery.finish(throwing: PromiseInbox.incomplete)
        }
      }
    }
  }

  func files(timeout: Duration = .seconds(300)) async throws -> PromisedSelection {
    guard started, !awaiting else { throw PromiseInbox.incomplete }
    awaiting = true
    let deadline = Task { [delivery] in
      try await Task.sleep(for: timeout)
      delivery.finish(throwing: PromiseInbox.incomplete)
    }
    defer {
      deadline.cancel()
      delivery.finish()
    }
    var completed = 0
    for try await _ in events {
      try Task.checkCancellation()
      completed += 1
      if completed == offers.count { break }
    }
    try Task.checkCancellation()
    guard completed == offers.count else { throw PromiseInbox.incomplete }
    // Legacy providers may announce one type for several files. Reject
    // partial or ambiguous deliveries, even with a successful callback.
    let names = try offers.map { offer in
      let names = offer.names()
      guard names.count == 1, let name = names.first else { throw PromiseInbox.incomplete }
      return name
    }
    let result = try await inbox.finish(names: names)
    try Task.checkCancellation()
    return result
  }
}
