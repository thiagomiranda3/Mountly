import Foundation

/// Match a newly opened directory to the one in the reviewed plan.
extension AdditionSelection {
  package func checkDestination(_ folder: LocalCopyFolder) throws {
    try plan.checkSessions()
    guard plan.targets[""] == folder.node else { throw FolderComparison.changed }
  }
}

extension S3AdditionSelection {
  package func checkSource(_ folder: LocalCopyFolder) throws {
    try plan.checkSessions()
    guard plan.roots[""] == folder.node else { throw FolderComparison.changed }
  }
}

extension QueuedAdditions {
  package func checkDestination(_ destination: LocalCopyFolder, using storage: Storage) throws {
    try Task.checkCancellation()
    guard matches(storage), folder == destination.node else { throw FolderComparison.changed }
  }
}
