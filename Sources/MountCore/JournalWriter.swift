import Foundation

/// One receiver owns an open descriptor and a disk reservation. No lock is
/// held while waiting for network data or writing to the filesystem.
final class JournalWriter {
  private let journal: Journal
  private let file: FileHandle
  private let progress: UploadReporter.Step?
  private var reservation: StagingSpace.Reservation?
  private var through: Int64 = 0
  private var closed = false
  private(set) var count: Int64 = 0

  init(_ journal: Journal, progress: UploadReporter.Step? = nil) throws {
    self.progress = progress
    self.journal = journal
    file = try journal.files.destination(journal.file)
    if let size = journal.expectedBytes {
      do {
        reservation = try StagingSpace.reserve(file.fileDescriptor, minimum: size)
        through = size
      } catch {
        close()
        throw error
      }
    }
  }

  private var invalid: Failure { Failure(L("Registro incompleto."), 400) }

  func write(contentsOf data: Data) throws {
    do {
      try Task.checkCancellation()
      let (end, overflow) = count.addingReportingOverflow(Int64(data.count))
      guard !closed, !overflow else { throw invalid }
      var next: StagingSpace.Reservation?
      if end > through {
        guard journal.expectedBytes == nil else { throw invalid }
        next = try StagingSpace.reserve(
          file.fileDescriptor, minimum: end - through, preferred: min(1 << 20, Int64.max - through))
      }
      // A write can straddle two windows. Retain both until it completes.
      try file.write(contentsOf: data)
      if let next {
        through += next.capacity
        reservation = next
      }
      count = end
      progress?.update(count, of: journal.expectedBytes)
    } catch {
      close()
      throw error
    }
  }

  /// Only a complete request can leave the receiving state. On failure,
  /// preserve everything written so far for explicit local recovery.
  func finish() throws {
    defer { close() }
    try Task.checkCancellation()
    guard !closed, journal.expectedBytes == nil || count == journal.expectedBytes else {
      throw invalid
    }
    if through > count { journal.files.releaseUnusedSpace(file.fileDescriptor) }
    try file.synchronize()
    try journal.files.checkDestination(journal.file, fd: file.fileDescriptor, count: count)
    try StagingSpace.check(file.fileDescriptor)
    try file.close()
    closed = true
  }

  func close() {
    if !closed {
      journal.files.releaseUnusedSpace(file.fileDescriptor)
      try? file.close()
      closed = true
    }
    reservation = nil
  }

  deinit { close() }
}
