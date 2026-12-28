import Foundation

enum Compatibility {
  // Relative paths only. Escape invisible controls and bound malformed server input.
  private static func display(_ path: String, distinguish: Bool = false) -> String {
    var result = "/"
    for scalar in path.unicodeScalars.prefix(4096) {
      switch scalar.properties.generalCategory {
      case .control, .format, .lineSeparator, .paragraphSeparator:
        result += scalar.escaped(asASCII: true)
      default:
        if distinguish && !scalar.isASCII {
          result += scalar.escaped(asASCII: true)
        } else {
          result.unicodeScalars.append(scalar)
        }
      }
    }
    return result + (path.utf8.count > 4096 ? "…" : "")
  }

  static func failure(_ reason: String, at path: String, network: Bool = true) -> Failure {
    let advice =
      network ? L("Escolha uma subpasta ou use o modo de rede.") : L("Escolha outra subpasta.")
    return Failure(reason + "\n" + display(path) + "\n" + advice, 409)
  }

  static func collision(in folder: String, _ a: String, _ b: String) -> Failure {
    let normalized = a == b && !a.utf8.elementsEqual(b.utf8)
    let reason =
      normalized
      ? L("Nomes equivalentes em Unicode.")
      : (a == b ? L("Nome duplicado nesta pasta.") : L("O exFAT não distingue estes nomes."))
    let advice =
      a == b ? L("Escolha outra subpasta.") : L("Escolha uma subpasta ou use o modo de rede.")
    let paths = [a, b].map { display(folder.appendingRemote($0), distinguish: normalized) }
    return Failure(([reason] + paths + [advice]).joined(separator: "\n"), 409)
  }
}
