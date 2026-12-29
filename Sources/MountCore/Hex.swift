private let lowerDigits = Array("0123456789abcdef".utf8)

/// Preserve leading zeroes and exact cache, checkpoint and lock names.
/// A formatter per byte is expensive on every small read.
func lowerHex(_ bytes: some Sequence<UInt8>) -> String {
  var result = [UInt8]()
  result.reserveCapacity(2 * bytes.underestimatedCount)
  for byte in bytes {
    result.append(lowerDigits[Int(byte >> 4)])
    result.append(lowerDigits[Int(byte & 15)])
  }
  return String(decoding: result, as: UTF8.self)
}
