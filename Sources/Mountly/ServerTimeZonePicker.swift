import MountCore
import SwiftUI

/// The search and the list of cities only exist while the popover is open.
struct ServerTimeZonePicker: View {
  @Binding var selection: String?
  @State private var showing = false

  var body: some View {
    LabeledContent(L("Fuso do servidor")) {
      Button {
        showing = true
      } label: {
        HStack(spacing: 5) {
          Text(Self.city(selection)).lineLimit(1).truncationMode(.middle)
          Image(systemName: "chevron.up.chevron.down").font(.caption2)
        }
      }
      .help(selection ?? L("Escolha o fuso usado nas datas das pastas do servidor."))
      .accessibilityLabel(L("Fuso do servidor"))
      .accessibilityValue(Self.title(selection))
      .popover(isPresented: $showing) {
        ServerZoneList(selected: selection) { id in
          selection = id
          showing = false
        }
      }
    }
  }

  nonisolated static func location(_ id: String, locale: Locale) -> String {
    guard id.contains("/"), let zone = TimeZone(identifier: id) else { return id }
    let format = Date.FormatStyle(locale: locale, timeZone: zone).timeZone(.exemplarLocation)
    return Date.now.formatted(format)
  }

  static func city(_ id: String?) -> String {
    guard let id else { return title(nil) }
    return location(id, locale: .current)
  }

  static func title(_ id: String?) -> String {
    id?.replacingOccurrences(of: "_", with: " ") ?? L("Horário deste Mac")
  }
}

struct ServerZoneList: View {
  let selected: String?
  let choose: (String?) -> Void
  @State private var query = ""
  @State private var translations = [String: String]()
  @FocusState private var focused: Bool

  @concurrent static func names(in locale: Locale) async throws -> [String: String] {
    var result = [String: String]()
    for id in TimeZone.knownTimeZoneIdentifiers {
      try Task.checkCancellation()
      result[id] = ServerTimeZonePicker.location(id, locale: locale)
    }
    return result
  }

  static func options(matching text: String, names: [String: String] = [:]) -> [String?] {
    let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "_", with: " ")
    let zones: [String?] = [nil, "UTC"] + TimeZone.knownTimeZoneIdentifiers.filter { $0 != "UTC" }
    if input.isEmpty { return zones }
    return zones.filter { id in
      if ServerTimeZonePicker.title(id).localizedStandardContains(input) { return true }
      guard let id, let title = names[id] else { return false }
      return title.localizedStandardContains(input)
    }
  }

  // Keep the selected zone near the top. The UTC offset is only a
  // visual aid here. File dates use the zone's rules on their own day.
  static func offset(_ id: String?, at date: Date) -> String {
    let zone = id.flatMap { TimeZone(identifier: $0) } ?? .current
    let minutes = zone.secondsFromGMT(for: date) / 60
    if minutes == 0 { return "UTC" }
    let sign = minutes < 0 ? "−" : "+"
    return String(format: "UTC%@%02d:%02d", sign, abs(minutes) / 60, abs(minutes) % 60)
  }

  private var choices: [String?] {
    var rows = Self.options(matching: query, names: translations)
    if query.isEmpty, let selected, let i = rows.firstIndex(of: selected), i > 2 {
      rows.insert(rows.remove(at: i), at: 2)
    }
    return rows
  }

  var body: some View {
    let rows = choices
    let now = Date.now
    VStack(alignment: .leading, spacing: 8) {
      Text(L("Fuso do servidor")).font(.headline)
      Text(L("Para datas sem fuso na listagem. Os arquivos no servidor ficam intactos."))
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      TextField(L("Buscar cidade ou região"), text: $query)
        .textFieldStyle(.roundedBorder).focused($focused)
        .onSubmit { if rows.count == 1 { choose(rows[0]) } }
        .submitScope()
      if rows.isEmpty {
        Text(L("Nenhum fuso encontrado.")).foregroundStyle(.secondary)
        Spacer()
      } else {
        ScrollView {
          LazyVStack(spacing: 0) {
            ForEach(rows, id: \.self) { id in
              Button {
                choose(id)
              } label: {
                HStack(spacing: 6) {
                  Image(systemName: "checkmark").foregroundStyle(.tint)
                    .opacity(id == selected ? 1 : 0).accessibilityHidden(true)
                  Text(ServerTimeZonePicker.city(id)).lineLimit(1)
                  Spacer(minLength: 0)
                  if id != "UTC" {
                    Text(Self.offset(id, at: now)).font(.caption.monospacedDigit())
                      .foregroundStyle(.secondary)
                  }
                }.padding(.vertical, 5).contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .help(ServerTimeZonePicker.title(id))
              .accessibilityLabel(ServerTimeZonePicker.title(id))
              .accessibilityAddTraits(id == selected ? .isSelected : [])
            }
          }.padding(.trailing, 14)
        }.id(query)
      }
    }
    .padding(14).frame(width: 318, height: 338, alignment: .topLeading)
    .onAppear { focused = true }
    .task {
      if let names = try? await Self.names(in: .current), !Task.isCancelled {
        translations = names
      }
    }
  }
}
