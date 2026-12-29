import Foundation

/// A label describes evidence that the host has now. Absence of evidence is
/// deliberately blank, never a "synced" checkmark. Order defines precedence.
package enum FinderMark: UInt8, CaseIterable, Codable, Sendable {
  case none, offline, pending, transfer, failure, conflict

  package var title: String {
    switch self {
    case .none: "Sem indicador local"
    case .offline: "Original salvo neste Mac"
    case .pending: "Alteração local para revisar"
    case .transfer: "Transferência em andamento"
    case .failure: "Leitura interrompida"
    case .conflict: "Conflito com o servidor"
    }
  }

  package var identifier: String { self == .none ? "" : "mountly-" + String(rawValue) }
}

/// Swift's String equality folds canonically equivalent Unicode. The same
/// spelling on two different servers can represent different keys.
package struct FinderMarks: Sendable {
  private var values = [Data: FinderMark]()
  package init() {}
  package subscript(_ path: String) -> FinderMark {
    get { values[Data(path.utf8)] ?? .none }
    set {
      let key = Data(path.utf8)
      if (values[key] ?? .none).rawValue < newValue.rawValue { values[key] = newValue }
    }
  }
}

package struct VisibleItems: Codable, Sendable {
  package static let limit = 256
  package static let bytes = 64 << 10
  private static let payloadLimit = 160 << 10

  package let id: UUID
  package let paths: [String]

  package static func valid(_ path: String) -> Bool {
    guard (1...4096).contains(path.utf8.count) else { return false }
    var text = path
    return text.withUTF8 { bytes in
      // Check all components in a single pass, without an array of slices.
      func component(_ start: Int, _ end: Int) -> Bool {
        guard start < end else { return false }
        if end - start > 2 || bytes[start] != 46 { return true }
        return end - start == 2 && bytes[start + 1] != 46
      }
      var start = 0
      var count = 1
      for i in bytes.indices {
        switch bytes[i] {
        case 0: return false
        case 47:
          guard count < 128, component(start, i) else { return false }
          count += 1
          start = i + 1
        default: break
        }
      }
      return component(start, bytes.count)
    }
  }

  package init(_ paths: [String]) {
    self.paths = paths
    id = UUID()
  }

  private var valid: Bool {
    paths.count <= Self.limit && paths.reduce(0, { $0 + $1.utf8.count }) <= Self.bytes
      && paths.allSatisfy(Self.valid)
      && Set(paths.map { Data($0.utf8) }).count == paths.count
  }

  package func encode() -> Data? {
    guard valid, let result = try? PropertyListEncoder().encode(self),
      result.count <= Self.payloadLimit
    else { return nil }
    return result
  }

  package static func decode(_ data: Data) -> Self? {
    guard data.count <= payloadLimit,
      let value = try? PropertyListDecoder().decode(Self.self, from: data), value.valid
    else { return nil }
    return value
  }

  private struct Reply: Codable {
    let id: UUID
    let marks: [FinderMark]
  }

  package func response(_ marks: [FinderMark]) -> Data? {
    guard marks.count == paths.count else { return nil }
    return try? PropertyListEncoder().encode(Reply(id: id, marks: marks))
  }

  package func read(_ data: Data) -> [FinderMark]? {
    guard data.count <= 8192,
      let value = try? PropertyListDecoder().decode(Reply.self, from: data),
      value.id == id, value.marks.count == paths.count
    else { return nil }
    return value.marks
  }
}

/// Use complete path components. Do not standardize paths through the file
/// system, resolve symlinks, or query attributes on a mounted volume here.
package enum FinderRoots {
  package static func validVolume(_ name: String) -> Bool {
    name.utf8.count <= 255 && !name.utf8.contains(47) && VisibleItems.valid(name)
  }

  package static func location(_ url: URL, to root: URL) -> (volume: String, path: String)? {
    guard let path = relative(url, to: root) else { return nil }
    // A combining mark at the start of a filename can join the preceding
    // slash in a Swift Character. File separators are bytes.
    let bytes = path.utf8
    guard let slash = bytes.firstIndex(of: 47) else {
      return bytes.count <= 255 ? (path, "") : nil
    }
    let name = bytes[..<slash]
    guard name.count <= 255 else { return nil }
    return (
      String(decoding: name, as: UTF8.self),
      String(decoding: bytes[bytes.index(after: slash)...], as: UTF8.self)
    )
  }

  package static func relative(_ url: URL, to root: URL) -> String? {
    guard url.isFileURL, root.isFileURL, url.host?.isEmpty != false,
      url.query == nil, url.fragment == nil
    else { return nil }
    let prefix = root.path + "/"
    let bytes = url.path.utf8
    guard bytes.starts(with: prefix.utf8) else { return nil }
    let path = String(decoding: bytes.dropFirst(prefix.utf8.count), as: UTF8.self)
    return VisibleItems.valid(path) ? path : nil
  }
}

/// Paths only flow back to the host. The only response is an array of states
/// for the same view generation. No file or account operations are exposed.
@objc(MountlyIndicatorHost) package protocol IndicatorHost {
  func observe(_ data: Data)
}
@objc(MountlyIndicatorView) package protocol IndicatorView {
  func activate(_ name: String)
  func apply(_ data: Data)
}

package enum IndicatorService {
  package static let app = "io.github.thiagomiranda3.Mountly"
  package static let plugin = app + ".Finder"
  package static let name = NSFileProviderServiceName(plugin + ".indicators")
  package static let ready = Notification.Name(plugin + ".ready")
}

package final class IndicatorViewReceiver: NSObject, IndicatorView, Sendable {
  private let ready: @Sendable (String) -> Void
  private let response: @Sendable (Data) -> Void
  package init(
    activate: @escaping @Sendable (String) -> Void, apply: @escaping @Sendable (Data) -> Void
  ) {
    ready = activate
    response = apply
  }

  package func activate(_ name: String) {
    guard FinderRoots.validVolume(name) else { return }
    ready(name)
  }
  package func apply(_ data: Data) {
    guard data.count <= 8192 else { return }
    response(data)
  }
}

package final class IndicatorHostReceiver: NSObject, IndicatorHost, Sendable {
  private let receive: @Sendable (VisibleItems) -> Void
  package init(_ receive: @escaping @Sendable (VisibleItems) -> Void) { self.receive = receive }
  package func observe(_ data: Data) {
    if let view = VisibleItems.decode(data) { receive(view) }
  }
}

/// Foundation delivers XPC callbacks on a private queue. Hold the thread-safe
/// connection weakly so the exported receiver cannot keep its owner alive.
package final class IndicatorPeer: @unchecked Sendable {
  package private(set) weak var connection: NSXPCConnection?
  package init(_ connection: NSXPCConnection) { self.connection = connection }
}
