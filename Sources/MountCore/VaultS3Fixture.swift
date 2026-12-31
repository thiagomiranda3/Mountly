#if DEBUG
  import Foundation

  extension LocalVault {
    /// The preview uses a different bundle ID and a disposable directory.
    /// Keep its rclone configuration outside the application's real storage.
    @concurrent package static func prepareS3Fixture(
      in base: URL, storage: Storage, tool: URL
    ) async throws -> S3VaultUpload {
      let profile = storage.profile
      guard CommandLine.arguments.contains("--smoke-test"),
        base.deletingLastPathComponent().standardizedFileURL.path
          == URL.temporaryDirectory.standardizedFileURL.path,
        profile.endpoint == "127.0.0.1", profile.bucket == "mountly-test",
        profile.root == "review-panel", profile.acceptsS3Vault
      else { throw Failure("Expected a local S3 fixture") }
      let parent = try await LocalCopyFolder.inspect(base)
      let file = base.appending(path: "Private input.txt")
      try Data("Vault from the app".utf8).write(to: file, options: .withoutOverwriting)
      let input = try await select(file)
      let folder = base.appending(path: "Cofre", directoryHint: .isDirectory)
      let configuration = base.appending(path: "Session", directoryHint: .isDirectory)
      let vault = try LocalVault(password: UUID().uuidString, binary: tool, base: configuration)
      try vault.seal(input, to: folder, in: parent) { _ in }
      let source = try await LocalCopyFolder.inspect(folder)
      let contents = try vault.inspectContents(folder, in: source)
      return try await contents.reviewS3Vault(for: storage)
    }
  }
#endif
