#if DEBUG
  import MountCore
  import SwiftUI

  @MainActor enum RuleProbe {
    static func run(_ model: Manager) async throws {
      guard Manager.defaults !== UserDefaults.standard, model.profiles.isEmpty else {
        throw Failure("Expected isolated settings")
      }
      let privateName = "private-\(UUID().uuidString)"
      model.simulatedNetwork = NetworkConditions(
        wireless: true, ethernet: false, standard: false, ssid: privateName)
      var ids = [UUID]()
      for (name, rule) in [
        ("Studio", MountNetwork.ethernet), ("Archive", .standard), ("Office", .vpn),
      ] {
        var p = Profile()
        p.name = name
        p.kind = .demo
        p.auto = true
        p.networkRule = rule
        try model.save(Account(p))
        ids.append(p.id)
      }
      defer { for id in ids { try? model.remove(id) } }
      func waitForRules() async throws {
        for _ in 0..<8 {
          guard let task = model.ruleEvaluation else { throw Failure("Missing network check") }
          await task.value
          if task == model.ruleEvaluation { return }
        }
        throw Failure("Unstable test route")
      }
      try await waitForRules()
      guard
        model.networkDecisions == [
          ids[0]: .decision(.ethernet), ids[1]: .decision(.standard), ids[2]: .decision(.vpn),
        ], model.mounts.isEmpty, model.working.isEmpty, model.history.isEmpty,
        model.wifi == nil, model.automaticTriggers.isEmpty
      else { throw Failure("Unexpected network decisions") }
      try capture(Panel(model: model), "rule-waiting")
      var privateProfile = Profile()
      privateProfile.auto = true
      privateProfile.wifi = privateName
      for rule in [MountNetwork.vpn, .standard, .wireless] {
        privateProfile.networkRule = rule
        let trigger = privateProfile.automaticTrigger
        guard trigger.contains(L("Rede Wi-Fi configurada")), !trigger.contains(privateName),
          rule == .wireless || trigger.contains(" + ")
        else { throw Failure("Network name exposed or combined rule missing") }
      }
      // Exercise long labels without activating location services or
      // changing the permissions of the user's running application.
      model.networkDecisions[ids[0]] = .needsAccess
      model.networkDecisions[ids[1]] = .decision(.allowed)
      model.networkDecisions[ids[2]] = .decision(.ambiguous)
      try capture(Panel(model: model), "rule-messages")
      model.simulatedNetwork = NetworkConditions(
        wireless: true, ethernet: true, standard: true, ssid: privateName, vpn: true)
      model.scheduleNetworkRules()
      try await waitForRules()
      guard model.networkDecisions.count == 3,
        model.networkDecisions.values.allSatisfy({ $0 == .decision(.ambiguous) }),
        model.mounts.isEmpty, model.working.isEmpty
      else { throw Failure("Ambiguous route must not start a mount") }
      for id in ids { try model.remove(id) }
      ids.removeAll()
      guard model.networkDecisions.isEmpty, model.ruleEvaluation == nil,
        model.vpn == nil, model.wifi == nil, model.sessionEvents == nil
      else { throw Failure("Inactive rules retained state") }
      print(
        "PASS network captions, hidden Wi-Fi name, combined trigger, ambiguous route and cleanup")
    }

    static func exerciseMounts(_ model: Manager, ids: inout [UUID]) async throws {
      let wireless = NetworkConditions(
        wireless: true, ethernet: false, standard: true, ssid: nil)
      let wired = NetworkConditions(wireless: false, ethernet: true, standard: true, ssid: nil)
      var p = Profile()
      p.kind = .demo
      p.localDisk = true
      p.name = "Rule-" + String(p.id.uuidString.prefix(6))
      p.auto = true
      p.networkRule = .ethernet
      ids.append(p.id)
      model.simulatedNetwork = wireless
      try model.save(Account(p))
      try capture(
        Editor(model: model, account: Account(p), close: {}).frame(width: 368), "network-rule")
      func connect(_ state: NetworkConditions) {
        model.simulatedNetwork = state
        model.scheduleNetworkRules()
      }
      func settle() async throws {
        try await Task.sleep(for: .milliseconds(1400))
        for _ in 0..<200 where model.busy { try await Task.sleep(for: .milliseconds(100)) }
      }
      for _ in 0..<20 {
        connect(wired)
        connect(wireless)
      }
      try await settle()
      guard model.mounts.isEmpty, model.wifi == nil else {
        throw Failure("Transient route mounted")
      }
      guard model.networkDecisions[p.id] == .decision(.ethernet),
        model.automaticTriggers.isEmpty, model.history.isEmpty
      else { throw Failure("Incorrect trigger for transient network") }
      connect(wired)
      try await settle()
      guard model.mounts[p.id] != nil else { throw Failure("Wired mount missing") }
      guard model.automaticTriggers[p.id] == "Ethernet",
        model.history.first?.text.hasSuffix(" · Ethernet") == true
      else { throw Failure("Missing Ethernet trigger") }
      await model.eject(p.id)
      connect(wired)
      try await settle()
      guard model.mounts.isEmpty else { throw Failure("Eject was ignored") }
      guard model.automaticTriggers.isEmpty,
        model.ruleCaption(Summary(p)) == RuleNotice.decision(.allowed).caption
      else { throw Failure("Missing manual eject state") }
      try capture(Panel(model: model), "rule-ejected")
      // Save a second profile on the same stable path. Defer its first
      // automatic check until after a complete manual mount and eject.
      var late = Profile()
      late.name = "Late-" + String(late.id.uuidString.prefix(6))
      late.kind = .demo
      late.auto = true
      late.networkRule = .ethernet
      late.localDisk = true
      ids.append(late.id)
      try model.save(Account(late))
      model.ruleEvaluation?.cancel()
      model.mount(Summary(late))
      try await settle()
      guard model.mounts[late.id] != nil, model.ruleCaption(Summary(late)) == nil,
        model.networkDecisions[late.id] == nil
      else { throw Failure("Expected a manual mount before the first rule decision") }
      await model.eject(late.id)
      guard model.mounts.isEmpty else { throw Failure("Early manual eject failed") }
      connect(wired)
      try await settle()
      guard model.mounts.isEmpty, model.networkDecisions[late.id] == .decision(.allowed)
      else { throw Failure("A late network evaluation reversed the manual eject") }
      connect(wireless)
      try await settle()
      connect(wired)
      try await settle()
      guard let live = model.mounts[p.id] else { throw Failure("Rule did not rearm") }
      guard model.mounts[late.id] != nil, model.automaticTriggers[late.id] == "Ethernet"
      else { throw Failure("An early manual eject disabled the next valid trigger") }
      await model.eject(late.id)
      try model.remove(late.id)
      print("PASS manual eject before initial network evaluation, then successful rearm")
      connect(wireless)
      try await settle()
      guard model.mounts[p.id] == live else {
        throw Failure("Network change ejected an open disk")
      }
      await model.eject(p.id)
      try model.remove(p.id)
      p.networkRule = .vpn
      try model.save(Account(p))
      let tunnel = NetworkConditions(
        wireless: true, ethernet: false, standard: true, ssid: nil, vpn: true)
      connect(tunnel)
      connect(wireless)
      try await settle()
      guard model.mounts.isEmpty, model.wifi == nil, model.vpn != nil else {
        throw Failure("VPN monitor or transient rule")
      }
      connect(tunnel)
      try await settle()
      guard let active = model.mounts[p.id] else { throw Failure("Missing VPN mount") }
      connect(wireless)
      try await settle()
      guard model.mounts[p.id] == active else { throw Failure("VPN loss ejected volume") }
      guard model.automaticTriggers[p.id] == L("VPN do sistema"),
        model.networkDecisions[p.id] == .decision(.vpn),
        model.ruleCaption(Summary(p))?.hasPrefix(L("Regra usada")) == true
      else { throw Failure("Lost VPN trigger or reported current reachability") }
      try capture(Panel(model: model), "rule-mounted")
      await model.eject(p.id)
      try model.remove(p.id)
      guard model.vpn == nil, model.networkDecisions.isEmpty,
        model.automaticTriggers.isEmpty
      else { throw Failure("Unneeded VPN monitor or stale status") }
      print("PASS VPN rule, transient change, disconnection and observer release")
      print(
        "PASS network rule flapping, no SSID request, manual eject, rearm and no forced eject")
    }
  }
#endif
