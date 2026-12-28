import MountCore
import SwiftUI

struct S3ClassPicker: View {
  @Binding var profile: Profile
  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Picker(L("Novos arquivos"), selection: $profile.s3Class) {
        Text(L("Padrão do bucket")).tag(S3StorageClass?.none)
        ForEach(S3StorageClass.allCases, id: \.self) { value in
          Text(value.rawValue).tag(Optional(value))
        }
      }.onChange(of: profile.s3Class) { _, _ in profile.changeClassOnReplacement = nil }
      if profile.s3Class != nil {
        Toggle(
          L("Aplicar também nas substituições"),
          isOn: Binding(
            get: { profile.changeClassOnReplacement == true },
            set: { profile.changeClassOnReplacement = $0 }
          ))
        Text(
          L(
            "Verifique os custos de leitura, monitoramento e permanência mínima. Uma classe incompatível pode interromper o envio. Não haverá nova tentativa automática."
          )
        )
        .font(.caption).fixedSize(horizontal: false, vertical: true).foregroundStyle(.orange)
      }
      Text(
        L(
          "Por padrão, substituições mantêm a classe anterior. Cópias e renomeações dentro do S3 mantêm a classe da origem."
        )
      )
      .font(.caption).fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
    }
  }
}

struct S3ClassDetails: View {
  let storage: Storage
  let path: String
  let entry: Entry
  let close: () -> Void
  @State private var value: String?
  @State private var error: String?
  @State private var refresh = 0

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        icon("chevron.backward", L("Voltar"), close)
        Text(L("Armazenamento no S3")).font(.headline)
        Spacer()
        icon("arrow.clockwise", L("Atualizar")) { refresh += 1 }
          .disabled(value == nil && error == nil)
      }
      Text(path).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
      if let error {
        Text(error).font(.callout).foregroundStyle(.orange)
      } else if let value {
        LabeledContent(L("Classe atual"), value: value)
      } else {
        ProgressView().controlSize(.small)
      }
    }.task(id: refresh) {
      error = nil
      value = nil
      do {
        let current = try await storage.storageClass(path, entry: entry)
        try Task.checkCancellation()
        value = current
      } catch {
        if !Task.isCancelled { self.error = error.localizedDescription }
      }
    }
  }
}
