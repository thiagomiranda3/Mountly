import Foundation

/// All access to a remote handle and its caches is confined to this volume's queue.
package final class Storage: @unchecked Sendable {
  package let profile: Profile
  private let queue = DispatchQueue(label: "Mountly.volume", qos: .userInitiated)
  private let remote: Remote
  private let idle: DispatchSourceTimer
  private var folders = [String: (ContinuousClock.Instant, [Entry], [String: Int])]()
  private var block: (String, String, Int64, Data)?
  private var placeholders = [String: Date]()
  private var lastEnd: Int64 = -1
  private let idleSeconds: Int, maxBlock: Int
  private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical])
  package init(_ account: Account, idleSeconds: Int = 30, blockKiB: Int = 512) throws {
    try account.profile.validate()
    idle = DispatchSource.makeTimerSource(queue: queue)
    self.profile = account.profile
    self.remote = Remote(account)
    self.idleSeconds = max(1, idleSeconds)
    maxBlock = max(64, min(blockKiB, 4096)) * 1024
    idle.setEventHandler { [weak self] in
      self?.clear()
      self?.remote.disconnect()
    }
    idle.activate()
    pressure.setEventHandler { [weak self] in self?.refresh() }
    pressure.resume()
  }
  private func run<T: Sendable>(_ operation: @escaping @Sendable (Storage) throws -> T) async throws
    -> T
  {
    try Task.checkCancellation()
    return try await withCheckedThrowingContinuation { continuation in
      queue.async { [self] in
        let result = Result { try operation(self) }
        self.idle.schedule(deadline: .now() + Double(self.idleSeconds), repeating: .never)
        continuation.resume(with: result)
      }
    }
  }
  private func clear() {
    folders.removeAll()
    block = nil
    lastEnd = -1
  }
  package func refresh() { queue.async { self.clear() } }
  package func metrics() async throws -> (Int, Bool) {
    try await run { ($0.remote.requests, $0.remote.handle != nil) }
  }
  // Darwin may return decomposed names. Resolve each component to the bytes supplied by the server.
  private func canonical(_ path: String) throws -> String {
    var result = ""
    for name in try pathParts(path) {
      let (entries, index) = try listing(result)
      result = result.appendingRemote(
        index[name].map { entries[$0].name } ?? name.precomposedStringWithCanonicalMapping)
    }
    return result
  }
  private func listing(_ path: String) throws -> ([Entry], [String: Int]) {
    let ttl = profile.ttl > 0 ? profile.ttl : 15
    if let cached = folders[path], cached.0.duration(to: .now) < .seconds(ttl) {
      return (cached.1, cached.2)
    }
    let values = try remote.list(canonical(path))
    if folders.count >= 64 || folders.values.reduce(values.count, { $0 + $1.1.count }) > 25000 {
      folders.removeAll()
    }
    let index = Dictionary(
      uniqueKeysWithValues: values.enumerated().map { ($0.element.name, $0.offset) })
    folders[path] = (.now, values, index)
    return (values, index)
  }
  private func lookup(_ path: String) throws -> Entry? {
    if path.isEmpty { return .root }
    let (values, index) = try listing(parent(path))
    guard let name = path.split(separator: "/").last, let i = index[String(name)] else {
      return nil
    }
    return values[i]
  }
  package func list(_ path: String) async throws -> [Entry] {
    try await run { try $0.listing(path).0 }
  }
  package func stat(_ path: String) async throws -> Entry {
    try await run { store in
      guard let e = try store.lookup(path) else { throw Failure("Item não encontrado.", 404) }
      return e
    }
  }
  package func read(_ path: String, entry: Entry, at: Int64, count: Int) async throws -> Data {
    guard at >= 0, count >= 0, count <= 16 << 20, !entry.directory else {
      throw Failure("Intervalo inválido.", 416)
    }
    if at >= entry.size || count == 0 { return Data() }
    let n = min(count, Int(entry.size - at))
    return try await run { s in
      let reusable = !entry.etag.isEmpty || s.profile.kind == .demo
      if reusable, let (key, version, base, data) = s.block, key == path, version == entry.etag,
        at >= base, Int(at - base) <= data.count - n
      {
        return data.subdata(in: Int(at - base)..<Int(at - base) + n)
      }
      let length = (reusable && s.lastEnd == at) ? min(Int(entry.size - at), max(s.maxBlock, n)) : n
      let data = try s.remote.read(s.canonical(path), entry: entry, at: at, count: length)
      s.lastEnd = at + Int64(length)
      if reusable && length <= s.maxBlock { s.block = (path, entry.etag, at, data) }
      return data.prefix(n)
    }
  }
  package enum Change: Sendable {
    case put(URL, Entry?)
    case mkdir, delete
    case move(String)
  }
  package func apply(_ change: Change, to path: String) async throws {
    guard profile.canWrite, !path.isEmpty, try pathParts(path).joined(separator: "/") == path else {
      throw Failure("Somente leitura.", 403)
    }
    try await run { s in
      s.clear()
      defer { s.clear() }
      let path = try s.canonical(path)
      let current = try s.lookup(path)
      switch change {
      case .put(let file, let previous):
        guard previous == current, current?.directory != true else {
          throw Failure("Destino modificado.", 412)
        }
        if s.profile.kind == .sftp, previous != nil {
          guard previous?.size == 0, let deadline = s.placeholders[path], deadline > Date() else {
            throw Failure("Use um novo nome para salvar por SFTP.", 409)
          }
        }
        try s.remote.put(path, source: file, previous: previous)
        s.placeholders = s.placeholders.filter { $0.value > Date() }
        s.placeholders[path] = nil
        if s.profile.kind == .sftp, previous == nil,
          try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == 0
        {
          s.placeholders[path] = Date().addingTimeInterval(120)
        }
      case .mkdir:
        guard current == nil else { throw Failure("Já existe.", 405) }
        try s.remote.mkdir(path)
      case .delete:
        guard let e = current else { throw Failure("Item inexistente.", 404) }
        if e.directory, try !s.listing(path).0.isEmpty { throw Failure("Pasta não vazia.", 409) }
        try s.remote.delete(path, entry: e)
      case .move(let dest):
        guard let e = current, !dest.isEmpty, try pathParts(dest).joined(separator: "/") == dest,
          try s.lookup(dest) == nil
        else { throw Failure("Destino indisponível.", 412) }
        try s.remote.move(path, s.canonical(dest), entry: e)
      }
    }
  }
}
