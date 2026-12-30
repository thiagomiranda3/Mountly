import AppKit

// A missing SF Symbol leaves a clickable, invisible button. Check literal
// names against AppKit on the target Mac, without work at app launch.
let direct = #/(?:\bicon\(|system(?:Image|Name):|\bjump\([^,\n]+,)\s*"([a-zA-Z0-9.]+)"/#
let alternatives =
  #/(?:\bicon\(|system(?:Image|Name):)[^"]{1,350}\?\s*"([a-zA-Z0-9.]+)"\s*:\s*"([a-zA-Z0-9.]+)"/#
let badge = #/\(\.[a-zA-Z]+, "([a-zA-Z0-9.]+)", \.system[A-Z]/#
var names = Set<String>()
for path in CommandLine.arguments.dropFirst() {
  let source = try String(contentsOfFile: path, encoding: .utf8)
  for match in source.matches(of: direct) { names.insert(String(match.1)) }
  for match in source.matches(of: alternatives) {
    names.insert(String(match.1))
    names.insert(String(match.2))
  }
  for match in source.matches(of: badge) { names.insert(String(match.1)) }
}
let missing = names.filter { NSImage(systemSymbolName: $0, accessibilityDescription: nil) == nil }
guard !names.isEmpty, missing.isEmpty else {
  print("FAIL \(names.count) SF Symbols checked, missing:", missing.sorted())
  exit(1)
}
print("PASS \(names.count) SF Symbols in the app and Finder extension")
