import CMount
import Darwin
import Testing

// Stable CURLcode values used by channel_implicit_ftps_reset. The hosted
// Mac reported the connect failure; loopback commonly reaches TLS first.
private let connectFailed: Int32 = 7
private let handshakeFailed: Int32 = 35

@Test func ftpsControlLossRequiresNoExchange() {
  for code in [connectFailed, handshakeFailed] {
    for reason in [ECONNRESET, ECONNABORTED, EPIPE] {
      let os = Int(reason)
      #expect(channel_ftps_control_loss(code, os, 0, 0, 0) == 1)
      #expect(channel_ftps_control_loss(code, os, 1, 0, 0) == 0)
      #expect(channel_ftps_control_loss(code, os, 0, 1, 0) == 0)
      #expect(channel_ftps_control_loss(code, os, 0, 0, 1) == 0)
    }
  }
  for os in [0, Int(ECONNREFUSED)] {
    #expect(channel_ftps_control_loss(connectFailed, os, 0, 0, 0) == 1)
    #expect(channel_ftps_control_loss(handshakeFailed, os, 0, 0, 0) == 0)
  }
}

@Test func ftpsControlLossRejectsOtherFailuresEvenWithStaleSocketErrors() {
  // Resolution, timeout, abort, certificate, peer verification and login.
  for code: Int32 in [6, 28, 42, 58, 60, 67] {
    #expect(channel_ftps_control_loss(code, Int(ECONNRESET), 0, 0, 0) == 0)
  }
  for code in [connectFailed, handshakeFailed] {
    for os in [ETIMEDOUT, ENETUNREACH, EHOSTUNREACH, EMFILE, ENOMEM, EACCES] {
      #expect(channel_ftps_control_loss(code, Int(os), 0, 0, 0) == 0)
    }
  }
}
