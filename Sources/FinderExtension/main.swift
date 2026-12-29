import AppKit
import BadgeKit
import FinderSync
import Foundation

/// The sandbox's home belongs to the extension. Construct the account's
/// mount directory without enumerating it or requesting any file access.
nonisolated private var volumes: URL? { VolumeHome.base }
private enum VolumeHome {
  static let base: URL? = {
    var user = passwd()
    var result: UnsafeMutablePointer<passwd>?
    var buffer = [CChar](repeating: 0, count: 16 << 10)
    return buffer.withUnsafeMutableBufferPointer {
      guard getpwuid_r(getuid(), &user, $0.baseAddress, $0.count, &result) == 0, result != nil,
        let dir = user.pw_dir, let home = String(validatingCString: dir), home.hasPrefix("/")
      else { return nil }
      return URL(filePath: home, directoryHint: .isDirectory)
        .appendingPathComponent("Volumes", isDirectory: true)
    }
  }()
}

@objc(MountlyFinderSync)
final class MountlyFinderSync: FIFinderSync, NSXPCListenerDelegate, @unchecked Sendable {
  private let service = NSXPCListener.anonymous()
  private static let requirement: String? = {
    let host = Bundle.main.bundleURL.deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    return IndicatorService.requirement(for: host, identifier: IndicatorService.app)
  }()

  override init() {
    super.init()
    service.delegate = self
    service.resume()
    FIFinderSyncController.default().directoryURLs = volumes.map { [$0] } ?? []
    Task { @MainActor in
      Display.shared.register()
      DistributedNotificationCenter.default().postNotificationName(
        IndicatorService.ready, object: nil, userInfo: nil, deliverImmediately: true)
    }
  }

  deinit { service.invalidate() }

  override func supportedServiceNamesForItem(with url: URL) -> [NSFileProviderServiceName] {
    guard let volumes, url.isFileURL, url.path.utf8.elementsEqual(volumes.path.utf8)
    else { return [] }
    return [IndicatorService.name]
  }

  override func makeListenerEndpoint(forServiceName name: NSFileProviderServiceName, itemURL: URL)
    throws -> NSXPCListenerEndpoint
  {
    guard supportedServiceNamesForItem(with: itemURL).contains(name) else {
      throw CocoaError(.featureUnsupported)
    }
    return service.endpoint
  }

  func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection)
    -> Bool
  {
    guard connection.effectiveUserIdentifier == geteuid(), let requirement = Self.requirement
    else { return false }
    IndicatorService.approve(connection, requirement: requirement)
    let id = UUID()
    connection.exportedObject = IndicatorViewReceiver(
      activate: { [peer = IndicatorPeer(connection)] name in
        Task { @MainActor in
          guard let connection = peer.connection else { return }
          Display.shared.connect(name, id: id, connection: connection)
        }
      },
      apply: { data in
        Task { @MainActor in Display.shared.apply(data, from: id) }
      })
    connection.interruptionHandler = { [weak connection] in connection?.invalidate() }
    connection.invalidationHandler = {
      Task { @MainActor in Display.shared.disconnect(id) }
    }
    connection.resume()
    return true
  }

  override func requestBadgeIdentifier(for url: URL) {
    Task { @MainActor in Display.shared.request(url) }
  }

  override func beginObservingDirectory(at url: URL) {
    Task { @MainActor in Display.shared.enter(url) }
  }

  override func endObservingDirectory(at url: URL) {
    Task { @MainActor in Display.shared.leave(url) }
  }
}

@MainActor private final class Display {
  static let shared = Display()
  @MainActor private final class Volume {
    let root: URL
    var items = IndicatorWindow()
    var id: UUID?
    var connection: NSXPCConnection?
    var flush: Task<Void, Never>?
    init(_ root: URL) { self.root = root }

    func set(_ path: String, _ mark: FinderMark) {
      FIFinderSyncController.default().setBadgeIdentifier(
        mark.identifier,
        for: root.appendingPathComponent(path, isDirectory: false))
    }
    func reset() {
      flush?.cancel()
      flush = nil
      for path in items.reset() { set(path, .none) }
      connection?.invalidate()
      connection = nil
      id = nil
    }
    func changed() {
      guard flush == nil, items.pending, connection != nil else { return }
      flush = Task { @MainActor [weak self] in
        do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
        guard let self else { return }
        self.flush = nil
        guard let connection = self.connection, let data = self.items.snapshot().encode() else {
          return
        }
        let proxy = connection.remoteObjectProxyWithErrorHandler { [weak connection] _ in
          connection?.invalidate()
        }
        (proxy as? IndicatorHost)?.observe(data)
      }
    }
  }
  private var views = [Data: Volume]()

  func register() {
    let values: [(FinderMark, String, NSColor)] = [
      (.offline, "arrow.down.circle.fill", .systemGreen),
      (.pending, "clock.fill", .systemOrange),
      (.transfer, "arrow.up.arrow.down.circle.fill", .systemBlue),
      (.failure, "exclamationmark.circle.fill", .systemRed),
      (.conflict, "exclamationmark.triangle.fill", .systemRed),
    ]
    for (state, symbol, color) in values {
      let label = Bundle.main.localizedString(forKey: state.title, value: state.title, table: nil)
      guard
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
          .withSymbolConfiguration(.init(paletteColors: [.white, color]))
      else { continue }
      FIFinderSyncController.default().setBadgeImage(
        image, label: label,
        forBadgeIdentifier: state.identifier)
    }
  }

  func connect(_ name: String, id: UUID, connection: NSXPCConnection) {
    guard let volumes, views.values.allSatisfy({ $0.id != id }) else { return }
    let key = Data(name.utf8)
    let view = views[key] ?? Volume(volumes.appendingPathComponent(name, isDirectory: true))
    view.reset()
    view.connection = connection
    view.id = id
    views[key] = view
    if view.items.count > 0 { view.changed() }
  }

  func disconnect(_ id: UUID) {
    guard let key = views.first(where: { $0.value.id == id })?.key else { return }
    views.removeValue(forKey: key)?.reset()
  }

  private func split(_ url: URL) -> (String, String)? {
    guard let volumes, let path = FinderRoots.relative(url, to: volumes) else { return nil }
    let parts = path.split(separator: "/", maxSplits: 1)
    return (String(parts[0]), parts.count == 1 ? "" : String(parts[1]))
  }

  private func window(_ name: String) -> Volume? {
    guard let volumes else { return nil }
    let key = Data(name.utf8)
    if views[key] == nil {
      // Finder can request icons before the app has acquired its endpoint.
      // Limit this transient queue even for unrelated folders in ~/Volumes.
      guard views.values.lazy.filter({ $0.id == nil }).prefix(4).count < 4 else { return nil }
      let early = Volume(volumes.appendingPathComponent(name, isDirectory: true))
      views[key] = early
      Task { @MainActor [weak early] in
        try? await Task.sleep(for: .seconds(3))
        if let early, early.id == nil, views[key] === early { views[key] = nil }
      }
    }
    return views[key]
  }

  func enter(_ url: URL) {
    guard let (name, path) = split(url) else { return }
    window(name)?.items.enter(path)
  }

  func request(_ url: URL) {
    guard let (name, path) = split(url), !path.isEmpty, let view = window(name) else { return }
    if let mark = view.items.mark(path) {
      view.set(path, mark)
      return
    }
    for old in view.items.request(path) { view.set(old, .none) }
    view.changed()
  }

  func leave(_ url: URL) {
    guard let (name, path) = split(url), let view = views[Data(name.utf8)] else { return }
    view.items.leave(path)
    view.changed()
  }

  func apply(_ data: Data, from id: UUID) {
    guard let view = views.values.first(where: { $0.id == id }) else { return }
    for (path, mark) in view.items.update(data) { view.set(path, mark) }
  }
}
