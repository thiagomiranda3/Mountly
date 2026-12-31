import CMount
import Foundation

/// Short-lived subprocesses with bounded output and a deadline. Never pass an
/// account password or token as an argument. Do not propagate tool diagnostics.
enum Helper {
  /// Packaged helpers live in a signed, fixed location. Never search
  /// PATH, the current working directory or extensions for this tool.
  static func bundledRclone(in bundle: Bundle) -> URL? {
    guard bundle.bundleIdentifier == "io.github.thiagomiranda3.Mountly" else { return nil }
    let directory = bundle.bundleURL.appending(path: "Contents/Helpers", directoryHint: .isDirectory)
    let tool = directory.appending(path: "rclone")
    var state = stat()
    guard lstat(directory.path, &state) == 0, state.st_mode & S_IFMT == S_IFDIR,
      lstat(tool.path, &state) == 0, state.st_mode & S_IFMT == S_IFREG,
      access(tool.path, X_OK) == 0
    else { return nil }
    return tool
  }

  static func installed(_ name: String) throws -> URL {
    if name == "rclone", let client = bundledRclone(in: .main) { return client }
    for root in ["/opt/homebrew/bin/", "/usr/local/bin/"] {
      let path = root + name
      if FileManager.default.isExecutableFile(atPath: path) { return URL(filePath: path) }
    }
    throw Failure(String(format: L("Instale %@ para usar este recurso."), name))
  }

  struct WorkingFiles: Sendable {
    let directory: FileHandle
    var input: FileHandle?
    // Output remains in the parent process. The child never receives a
    // writable descriptor or a path into the destination folder.
    var output: FileHandle?
  }

  #if DEBUG
    @TaskLocal static var wroteBlock: (@Sendable (Int) -> Void)?
  #endif

  private static let writeBlock: receive_fn = { context, bytes, size in
    guard let context, !Task.isCancelled else { return 0 }
    guard let bytes else { return size == 0 ? 1 : 0 }
    let fd = Unmanaged<FileHandle>.fromOpaque(context).takeUnretainedValue().fileDescriptor
    var offset = 0
    while offset < size {
      let count = Darwin.write(fd, bytes.advanced(by: offset), size - offset)
      if count < 0 && errno == EINTR { continue }
      guard count > 0 else { return 0 }
      offset += count
    }
    #if DEBUG
      wroteBlock?(offset)
    #endif
    return 1
  }

  static func run(
    _ tool: URL, _ arguments: [String], env: [String: String] = [:], limit: Int, timeout: Int = 90,
    pipe: ReadPipe? = nil, cancellable: Bool = false, standardInput: Data = Data(),
    files: WorkingFiles? = nil, session: Storage.ReadSession? = nil
  ) throws -> Data {
    let interruptible = cancellable || session != nil
    if interruptible { try Task.checkCancellation() }
    try session?.check()
    let environment = env.merging([
      "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory(), "LANG": "en_US.UTF-8",
    ]) { given, _ in given }
    let args = [tool.path] + arguments
    let vars = environment.map { $0.key + "=" + $0.value }
    let failure = Failure(
      String(
        format: L("Falha no %@. Verifique a configuração local e o acesso ao arquivo."),
        tool.lastPathComponent),
      502)
    guard (args + vars).allSatisfy({ !$0.utf8.contains(0) }), limit > 0,
      pipe != nil || files?.output != nil || limit <= 32 << 20
    else {
      throw failure
    }
    let argv = args.map { strdup($0) } + [nil]
    let envp = vars.map { strdup($0) } + [nil]
    var ptr: UnsafeMutablePointer<UInt8>?
    var count = 0, mappingLength = 0
    defer {
      argv.forEach { free($0) }
      envp.forEach { free($0) }
    }
    let receiver: receive_fn?
    let context: UnsafeMutableRawPointer?
    if let output = files?.output {
      guard pipe == nil, files?.input == nil, output.fileDescriptor >= 3 else { throw failure }
      receiver = writeBlock
      context = Unmanaged.passUnretained(output).toOpaque()
    } else {
      receiver = pipe == nil ? nil : ReadPipe.receiver
      context = pipe.map { Unmanaged.passUnretained($0).toOpaque() }
    }
    defer { withExtendedLifetime((pipe, files)) {} }
    if let files {
      guard files.directory.fileDescriptor >= 3,
        files.input.map({ $0.fileDescriptor >= 3 }) ?? true
      else { throw failure }
    }
    guard !argv.dropLast().contains(nil), !envp.dropLast().contains(nil) else { throw failure }
    // A volume request runs on its serial dispatch queue, where the
    // awaiting task's cancellation is not visible to Task.isCancelled.
    // The borrowed context lives only for this synchronous helper_run.
    let stop: helper_cancel_fn = { pointer in
      if Task.isCancelled { return 1 }
      do {
        try pointer?.assumingMemoryBound(to: Storage.ReadSession?.self).pointee?.check()
        return 0
      } catch { return 1 }
    }
    let result = withUnsafePointer(to: session) { signal in
      standardInput.withUnsafeBytes { input in
        helper_run(
          argv, envp, limit, Int32(timeout), &ptr, &count, &mappingLength, receiver, context,
          interruptible ? stop : nil, signal,
          input.bindMemory(to: UInt8.self).baseAddress, input.count,
          files?.directory.fileDescriptor ?? -1, files?.input?.fileDescriptor ?? -1)
      }
    }
    // Take ownership before the postchecks. A cancelled helper can leave
    // an empty or partial range, or deliver all bytes and then exit in error.
    let response = Remote.takeResponse(ptr, count: count, mappingLength: mappingLength)
    try session?.check()
    if interruptible { try Task.checkCancellation() }
    guard result == 0 else { throw failure }
    if !response.isEmpty && (count < 64 << 10 || count < limit / 2) {
      return response.withUnsafeBytes { Data($0) }
    }
    return response
  }
}

struct Rclone: Sendable {
  let binary: URL
  let config: URL?
  private let guided: CloudConfiguration?
  let profile: Profile
  private struct Item: Decodable { let Name: String, IsDir: Bool, Size: Int64, ModTime: String? }
  private struct Catalog: DecodableWithConfiguration {
    let entries: [Entry]
    struct Options {
      let path: String
      let remaining: Int?
      let session: Storage.ReadSession?
    }

    init(from decoder: any Decoder, configuration: Options) throws {
      var rows = try decoder.unkeyedContainer()
      if let count = rows.count, count > 0 {
        try Listing.checkCapacity(
          count - 1, in: configuration.path, remaining: configuration.remaining)
      }
      let precise = ISO8601DateFormatter()
      let basic = ISO8601DateFormatter()
      precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
      var dates = [String: Date]()
      var values = [Entry]()
      while !rows.isAtEnd {
        if values.count.isMultiple(of: 256) { try configuration.session?.check() }
        try Listing.checkCapacity(
          values.count, in: configuration.path, remaining: configuration.remaining)
        let item = try rows.decode(Item.self)
        let stamp = item.ModTime ?? ""
        let modified: Date
        if let date = dates[stamp] {
          modified = date
        } else {
          modified = precise.date(from: stamp) ?? basic.date(from: stamp) ?? .distantPast
          if dates.count < 4096 { dates[stamp] = modified }
        }
        values.append(
          Entry(
            name: item.Name, directory: item.IsDir,
            size: item.IsDir ? 0 : item.Size, modified: modified))
      }
      entries = try Listing.checked(values, in: configuration.path)
    }
  }

  init(account: Account, binary: URL? = nil) throws {
    try self.init(
      profile: account.profile, binary: binary, config: nil,
      guided: account.checkedConfiguration())
  }

  init(profile: Profile, binary: URL? = nil, config: URL? = nil) throws {
    try self.init(profile: profile, binary: binary, config: config, guided: nil)
  }

  private init(profile: Profile, binary: URL?, config: URL?, guided: CloudConfiguration?) throws {
    try profile.validate()
    guard profile.kind.cloud, (profile.browserLogin == true) == (guided != nil),
      guided == nil || config == nil
    else { throw Failure(L("Protocolo incompatível.")) }
    self.guided = guided
    self.binary = try binary ?? Helper.installed("rclone")
    self.config = config
    self.profile = profile
  }
  func verify(session: Storage.ReadSession? = nil) throws {
    let result = try invoke(
      ["listremotes", "--json", "--exact", "--name", profile.host], limit: CloudRemotes.limit,
      session: session)
    let matches = try CloudRemotes.matching(profile.kind, in: result)
    guard matches.contains(where: { $0.utf8.elementsEqual(profile.host.utf8) }) else {
      throw Failure(L("Remoto ausente ou de outro tipo no rclone."))
    }
  }
  private func invoke(
    _ command: [String], limit: Int, pipe: ReadPipe? = nil, session: Storage.ReadSession? = nil
  ) throws -> Data {
    var args = [
      "--retries", "1", "--low-level-retries", "2", "--timeout", "25s",
      "--contimeout", "10s",
    ]
    if let config { args += ["--config", config.path] }
    if profile.bandwidth > 0 { args += ["--bwlimit", "\(profile.bandwidth)K"] }
    if let guided {
      return try guided.run(binary, args + command, limit: limit, pipe: pipe, session: session)
    }
    return try Helper.run(
      binary, ["--ask-password=false"] + args + command, limit: limit, pipe: pipe, session: session)
  }
  func list(
    _ path: String, remaining: Int? = nil, session: Storage.ReadSession? = nil
  ) throws -> [Entry] {
    let target = try profile.host + ":" + profile.path(path)
    let response = try invoke(["lsjson", "--no-mimetype", target], limit: 32 << 20, session: session)
    let entries = try JSONDecoder().decode(
      Catalog.self, from: response,
      configuration: Catalog.Options(path: path, remaining: remaining, session: session)
    ).entries
    try session?.check()
    return entries
  }
  func stream(_ path: String, range: Range<Int64>, to output: ReadPipe) throws {
    let target = try profile.host + ":" + profile.path(path)
    _ = try invoke(
      [
        "cat", "--offset", String(range.lowerBound), "--count", String(range.count),
        "--buffer-size", "128K", target,
      ], limit: range.count, pipe: output)
  }
  func read(
    _ path: String, at: Int64, count: Int, session: Storage.ReadSession? = nil
  ) throws -> Data {
    let target = try profile.host + ":" + profile.path(path)
    let data = try invoke(
      ["cat", "--offset", String(at), "--count", String(count), "--buffer-size", "128K", target],
      limit: count, session: session)
    guard data.count == count else { throw Failure(L("Leitura incompleta."), 502) }
    return data
  }
}

extension Account {
  package static var supportsLinks: Bool { (try? Helper.installed("aws")) != nil }
  @concurrent package func link(_ path: String) async throws -> URL {
    try profile.validate()
    guard profile.kind == .s3, !path.isEmpty, !secret.isEmpty || profile.awsProfile != nil else {
      throw Failure(L("Informe uma conta S3 e um arquivo."))
    }
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(
      at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: dir) }
    let config = dir.appendingPathComponent("config")
    try Data("[default]\ns3 =\n    signature_version = s3v4\n    addressing_style = path\n".utf8)
      .write(to: config)
    let keys = profile.awsProfile == nil ? nil : try AWSSession().resolve(profile)
    if let keys, !keys.token.isEmpty, keys.expires.timeIntervalSinceNow < 900 {
      throw Failure(L("Renove a sessão da AWS antes de criar o link."))
    }
    var env = [
      "HOME": dir.path, "AWS_CONFIG_FILE": config.path, "AWS_SHARED_CREDENTIALS_FILE": "/dev/null",
      "AWS_EC2_METADATA_DISABLED": "true", "AWS_ACCESS_KEY_ID": keys?.user ?? profile.user,
      "AWS_SECRET_ACCESS_KEY": keys?.secret ?? secret, "AWS_DEFAULT_REGION": profile.region,
      "AWS_PAGER": "",
    ]
    let sessionToken = keys?.token ?? token
    if !sessionToken.isEmpty { env["AWS_SESSION_TOKEN"] = sessionToken }
    let key = try profile.path(path)
    let base = try profile.url(path)
    guard let url = URL(string: base), let scheme = url.scheme, let host = url.host else {
      throw Failure(L("Endereço inválido."))
    }
    let endpoint = scheme + "://" + host + (url.port.map { ":\($0)" } ?? "")
    let result = try Helper.run(
      Helper.installed("aws"),
      [
        "s3", "presign", "s3://" + profile.bucket + "/" + key, "--expires-in", "900",
        "--endpoint-url", endpoint, "--region", profile.region,
      ], env: env, limit: 32768, timeout: 20)
    guard
      let signed = URL(
        string: String(decoding: result, as: UTF8.self).trimmingCharacters(
          in: .whitespacesAndNewlines)),
      signed.host == host, signed.scheme == scheme, signed.port == url.port,
      signed.path.utf8.elementsEqual(url.path.utf8), signed.query != nil
    else { throw Failure(L("O link gerado não corresponde ao arquivo.")) }
    return signed
  }
}
