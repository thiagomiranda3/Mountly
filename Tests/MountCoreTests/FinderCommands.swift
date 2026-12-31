#if DEBUG
  import AppKit
  import Carbon
  import Testing

  /// Use the Finder's file operations on synthetic fixtures. The optional
  /// checks never activate a window, access the global pasteboard or ask
  /// for Automation permission.
  @MainActor enum FinderCommands {
    static let enabled = ProcessInfo.processInfo.environment["MOUNTLY_FINDER_NATIVE"] == "1"

    static func inspect(_ file: URL, under root: URL) throws {
      let result = try run(
        """
        on inspectItem(itemPath)
          set theFile to POSIX file itemPath as alias
          tell application "Finder" to return name of theFile
        end inspectItem
        """, "inspectitem", [file], under: root)
      try #require(result.stringValue == file.lastPathComponent)
    }

    static func run(_ source: String, _ method: String, _ urls: [URL], under root: URL) throws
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
      command.setParam(args, forKeyword: AEKeyword(keyDirectObject))
      var error: NSDictionary?
      let response = script.executeAppleEvent(command, error: &error)
      try #require(error == nil, "Finder \(method) failed: \(String(describing:error))")
      return response
    }
  }
#endif
