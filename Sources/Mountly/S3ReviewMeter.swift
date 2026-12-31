import MountCore
import SwiftUI

/// Each phase measures different bytes. Only earlier items belong to the
/// confirmed batch counter. UploadProgress owns the current file's rate.
enum S3ReviewMeter {
  case file(S3ReviewProgress.Item, UploadProgress)
  case folder(S3ReviewProgress.Item)
  case checkingPrefix
  case checkingBatch

  private var item: S3ReviewProgress.Item? {
    switch self {
    case .file(let item, _), .folder(let item): item
    case .checkingPrefix, .checkingBatch: nil
    }
  }

  static func label(_ item: S3ReviewProgress.Item) -> String {
    guard item.count > 1 else { return item.name }
    return String(format: L("Item %lld de %lld"), Int64(item.number), Int64(item.count)) + " · "
      + item.name
  }

  init?(_ sample: S3ReviewProgress, previous: Self?) {
    if case .checkingBatch = previous { return nil }
    switch sample {
    case .file(let item, let update):
      var job: UploadProgress
      if case .file(item, let prior) = previous {
        job = prior
      } else {
        job = UploadProgress(path: Self.label(item))
      }
      guard job.observe(update) else { return nil }
      self = .file(item, job)
    case .folder(let item): self = .folder(item)
    case .checkingPrefix: self = .checkingPrefix
    case .checkingBatch: self = .checkingBatch
    }
    if let item, let earlier = previous?.item {
      guard earlier.count == item.count, earlier.prior <= item.prior,
        earlier.number < item.number || earlier == item
      else { return nil }
    }
  }

  var prior: Int64? { item?.prior }
}

struct S3ReviewDetails: View {
  let meter: S3ReviewMeter
  var preparing = false

  var body: some View {
    switch meter {
    case .file(_, let upload):
      UploadDetails(job: upload)
    case .folder(let item):
      Text(S3ReviewMeter.label(item)).lineLimit(1).truncationMode(.middle)
      Text(L("Criando pasta no S3…")).font(.caption)
    case .checkingPrefix:
      Text(L("Conferindo os itens antes de enviar o recibo…")).font(.callout)
    case .checkingBatch:
      Text(preparing ? L("Conferindo a seleção…") : L("Conferindo o lote…")).font(.callout)
    }
  }
}

extension Manager {
  func reviewedUpdates(_ id: UUID, control: DownloadControl) -> LatestUpdate<S3ReviewProgress> {
    LatestUpdate(spacingMS: 160) { [weak self, weak control] sample in
      guard let self, let control, var job = self.copies[id],
        job.control === control, job.outcome == nil,
        let meter = S3ReviewMeter(sample, previous: job.reviewMeter)
      else { return }
      if let prior = meter.prior, prior < job.total { job.done = prior }
      job.reviewMeter = meter
      self.copies[id] = job
    }
  }
}
