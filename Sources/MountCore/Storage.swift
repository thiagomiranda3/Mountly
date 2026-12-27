import Foundation

/// All access to a remote handle and its caches is confined to this volume's queue.
package final class Storage: @unchecked Sendable {
  package let profile: Profile
  private let queue = DispatchQueue(label: "Mountly.volume", qos: .userInitiated)
  private let remote: Remote
  private let idle: DispatchSourceTimer
  private var folders = [String: (ContinuousClock.Instant, [Entry], [String: Int], UInt64?)]()
  private var block: (String, String, Int64, Data)?
  private var lastEnd: Int64 = -1
  private var lastPath = ""
  private let cache: BlockCache
  private let idleSeconds: Int, maxBlock: Int
  private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical])
  package init(
    _ account: Account, idleSeconds: Int = 30, blockKiB: Int = 512, cache: BlockCache = .shared
  ) throws {
    try account.profile.validate()
    guard !account.profile.kind.native else { throw Failure(L("Use a montagem nativa do macOS.")) }
    idle = DispatchSource.makeTimerSource(queue: queue)
    self.profile = account.profile
    self.cache = cache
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
  func transferred() async throws -> Int64 { try await run { $0.remote.readBytes } }
  package func metrics() async throws -> (Int, Bool) {
    try await run { ($0.remote.requests, $0.remote.handle != nil) }
  }
  // Darwin may return decomposed names. Resolve each component to the bytes supplied by the server.
  private func canonical(_ path: String) throws -> String {
    var result = ""
    for name in try pathParts(path) {
      let (entries, index) = try listCanonical(result)
      result = result.appendingRemote(
        index[name].map { entries[$0].name } ?? name.precomposedStringWithCanonicalMapping)
    }
    return result
  }
  private func listing(_ path: String) throws -> ([Entry], [String: Int]) {
    if let hit = cached(path) { return hit }
    return try listCanonical(canonical(path))
  }
  private func cached(_ path: String) -> ([Entry], [String: Int])? {
    let ttl = profile.ttl > 0 ? profile.ttl : 15
    if let cached = folders[path], cached.0.duration(to: .now) < .seconds(ttl) {
      return (cached.1, cached.2)
    }
    return nil
  }
  private func listCanonical(_ path: String) throws -> ([Entry], [String: Int]) {
    if let hit = cached(path) { return hit }
    var values = try remote.list(path)
    if values.count > FolderPages.limit {
      values.sort { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
    }
    // Keep one large directory and the smaller ancestors used to resolve it.
    folders[path] = nil
    if values.count > 25000 { folders = folders.filter { $0.value.1.count <= 25000 } }
    var small = folders.values.reduce(0) { $0 + ($1.1.count <= 25000 ? $1.1.count : 0) }
    if values.count <= 25000 { small += values.count }
    for (key, old) in folders.sorted(by: { $0.value.0 < $1.value.0 }) {
      if small <= 25000 && folders.count < 64 { break }
      if old.1.count <= 25000 { small -= old.1.count }
      folders[key] = nil
    }
    var index = [String: Int](minimumCapacity: values.count)
    for (offset, value) in values.enumerated() { index[value.name] = offset }
    folders[path] = (.now, values, index, nil)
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
  // FSKit asks for one directory buffer at a time. Compute the directory
  // verifier once per listing instead of hashing every name on every page.
  package func snapshot(_ path: String) async throws -> ([Entry], UInt64) {
    try await run { volume in
      let values = try volume.listing(path).0
      if let verifier = volume.folders[path]?.3 { return (values, verifier) }
      var hash = Hasher()
      for entry in values {
        hash.combine(entry.name)
        hash.combine(entry.directory)
      }
      let version = UInt64(bitPattern: Int64(hash.finalize())) | 1
      volume.folders[path]?.3 = version
      return (values, version)
    }
  }
  package func filePath(_ path: String) async throws -> String {
    try await run { store in
      let resolved = try store.canonical(path)
      guard let entry = try store.lookup(resolved), !entry.directory else {
        throw Failure(L("Item não encontrado."), 404)
      }
      return resolved
    }
  }
  package func stat(_ path: String) async throws -> Entry {
    try await run { store in
      guard let e = try store.lookup(path) else { throw Failure(L("Item não encontrado."), 404) }
      return e
    }
  }
  package func read(_ path: String, entry: Entry, at: Int64, count: Int) async throws -> Data {
    guard at >= 0, count >= 0, count <= 16 << 20, !entry.directory else {
      throw Failure(L("Intervalo inválido."), 416)
    }
    if at >= entry.size || count == 0 { return Data() }
    let n = min(count, Int(entry.size - at))
    return try await run { s in
      let reusable = entry.etag.hasPrefix("\"") || s.profile.kind == .demo
      if reusable, let (key, version, base, data) = s.block, key == path, version == entry.etag,
        at >= base, Int(at - base) <= data.count - n
      {
        return data.subdata(in: Int(at - base)..<Int(at - base) + n)
      }
      let length =
        (reusable && s.lastPath == path && s.lastEnd == at)
        ? min(Int(entry.size - at), max(s.maxBlock, n)) : n
      let canonical = try s.canonical(path)
      let cacheKey =
        s.cache.enabled
        ? BlockCache.key(profile: s.profile, path: canonical, entry: entry, at: at, count: length)
        : nil
      let data: Data
      if let cacheKey, let hit = s.cache.get(cacheKey, count: length) {
        data = hit
      } else {
        data = try s.remote.read(canonical, entry: entry, at: at, count: length)
        if let cacheKey { s.cache.put(data, for: cacheKey) }
      }
      s.lastPath = path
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
  package func apply(
    _ change: Change, to path: String, progress: (@Sendable (Int64) -> Void)? = nil
  ) async throws {
    guard profile.canWrite, !path.isEmpty, try pathParts(path).joined(separator: "/") == path else {
      throw Failure(L("Somente leitura."), 403)
    }
    try await run { s in
      s.clear()
      defer { s.clear() }
      let path = try s.canonical(path)
      let current = try s.lookup(path)
      switch change {
      case .put(let file, let previous):
        guard previous == current, current?.directory != true else {
          throw Failure(L("Destino modificado."), 412)
        }
        s.remote.track(progress)
        defer { s.remote.track(nil) }
        try s.remote.put(path, source: file, previous: previous)
      case .mkdir:
        guard current == nil else { throw Failure(L("Já existe."), 405) }
        try s.remote.mkdir(path)
      case .delete:
        guard let e = current else { throw Failure(L("Item inexistente."), 404) }
        if e.directory, try !s.listing(path).0.isEmpty { throw Failure(L("Pasta não vazia."), 409) }
        try s.remote.delete(path, entry: e)
      case .move(let dest):
        guard let e = current, !dest.isEmpty, try pathParts(dest).joined(separator: "/") == dest,
          try s.lookup(dest) == nil
        else { throw Failure(L("Destino indisponível."), 412) }
        try s.remote.move(path, s.canonical(dest), entry: e)
      }
    }
  }
}
