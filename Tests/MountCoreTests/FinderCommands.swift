#if DEBUG
  import AppKit
  import Carbon
  import Testing

  @testable import MountCore

  /// Use the Finder's file operations on synthetic fixtures. The optional
  /// checks never activate a window, access the global pasteboard or ask
  /// for Automation permission.
  @MainActor enum FinderCommands {
    static let enabled = ProcessInfo.processInfo.environment["MOUNTLY_FINDER_NATIVE"] == "1"

    static func copy(_ selected: [URL], to destination: URL, under root: URL) throws {
      let result = try run(
        """
        on copyItems(paths)
          set targetFolder to (POSIX file (item 1 of paths)) as alias
          set chosen to {}
          repeat with n from 2 to count of paths
            set end of chosen to (POSIX file (item n of paths)) as alias
          end repeat
          tell application "Finder" to duplicate chosen to targetFolder
          return count of chosen
        end copyItems
        """, "copyitems", [destination] + selected, under: root)
      try #require(result.int32Value == selected.count)
    }

    static func copyOnConflict(
      _ source: URL, to folder: URL, replacing: Bool, under root: URL
    ) throws -> Int32 {
      let result = try run(
        """
        on copyToOccupied(paths)
          set chosen to (POSIX file (item 1 of paths)) as alias
          set destinationFolder to (POSIX file (item 2 of paths)) as alias
          try
            tell application "Finder" to duplicate chosen to destinationFolder \(replacing ? "with" : "without") replacing
            return 0
          on error theError number theNumber
            return theNumber
          end try
        end copyToOccupied
        """, "copytooccupied", [source, folder], under: root)
      return result.int32Value
    }

    static func duplicate(_ item: URL, under root: URL) throws -> URL {
      let reply = try run(
        """
        on copyBeside(paths)
          set chosen to (POSIX file (item 1 of paths)) as alias
          tell application "Finder"
            set copyItem to duplicate chosen
            if class of copyItem is list then set copyItem to item 1 of copyItem
            return name of copyItem
          end tell
        end copyBeside
        """, "copybeside", [item], under: root)
      let name = try #require(reply.stringValue)
      try #require(validComponent(name) && !name.contains(":") && name != item.lastPathComponent)
      return item.deletingLastPathComponent().appending(
        path: name, directoryHint: item.hasDirectoryPath ? .isDirectory : .notDirectory)
    }

    static func rename(_ item: URL, to name: String, under root: URL) throws -> URL {
      let reply = try run(
        """
        on renameItem(paths)
          set chosen to (POSIX file (item 1 of paths)) as alias
          set newName to item 2 of paths
          tell application "Finder" to set name of chosen to newName
          return true
        end renameItem
        """, "renameitem", [item], under: root, leaf: name)
      try #require(reply.booleanValue)
      return item.deletingLastPathComponent().appending(
        path: name, directoryHint: item.hasDirectoryPath ? .isDirectory : .notDirectory)
    }

    static func move(_ item: URL, to folder: URL, under root: URL) throws {
      let result = try run(
        """
        on moveItem(paths)
          set chosen to (POSIX file (item 1 of paths)) as alias
          set targetFolder to (POSIX file (item 2 of paths)) as alias
          tell application "Finder" to move chosen to targetFolder
          return true
        end moveItem
        """, "moveitem", [item, folder], under: root)
      try #require(result.booleanValue)
    }

    static func inspect(_ file: URL, under root: URL) throws {
      let result = try run(
        """
        on inspectItem(paths)
          set theFile to (POSIX file (item 1 of paths)) as alias
          tell application "Finder" to return name of theFile
        end inspectItem
        """, "inspectitem", [file], under: root)
      try #require(result.stringValue == file.lastPathComponent)
    }

    static func run(
      _ source: String, _ method: String, _ urls: [URL], under root: URL, leaf: String? = nil
    ) throws
      -> NSAppleEventDescriptor
    {
      try #require(enabled && root.lastPathComponent.hasPrefix("mountly-finder-"))
      let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.finder")
      let permission = AEDeterminePermissionToAutomateTarget(
        target.aeDesc, typeWildCard, typeWildCard, false)
      try #require(permission == noErr, "Finder Automation must already be authorized")
      let script = try #require(NSAppleScript(source: source))
      let command = NSAppleEventDescriptor(
        eventClass: AEEventClass(kASAppleScriptSuite), eventID: AEEventID(kASSubroutineEvent),
        targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
        transactionID: AETransactionID(kAnyTransactionID))
      command.setParam(
        NSAppleEventDescriptor(string: method), forKeyword: AEKeyword(keyASSubroutineName))
      let args = NSAppleEventDescriptor.list()
      for (index, url) in urls.enumerated() {
        try #require(
          url.isFileURL
            && url.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/"))
        args.insert(NSAppleEventDescriptor(string: url.path), at: index + 1)
      }
      if let leaf {
        try #require(validComponent(leaf) && !leaf.contains(":"))
        args.insert(NSAppleEventDescriptor(string: leaf), at: urls.count + 1)
      }
      let parameters = NSAppleEventDescriptor.list()
      parameters.insert(args, at: 1)
      command.setParam(parameters, forKeyword: AEKeyword(keyDirectObject))
      var error: NSDictionary?
      let response = script.executeAppleEvent(command, error: &error)
      if let error {
        throw NSError(
          domain: "FinderCommands", code: error["NSAppleScriptErrorNumber"] as? Int ?? -1,
          userInfo: [NSLocalizedDescriptionKey: "Finder \(method) failed: \(error)"])
      }
      return response
    }
  }
#endif
