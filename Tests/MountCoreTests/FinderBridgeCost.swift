import Foundation
import Testing

@testable import MountCore

/// Isolate the Finder transport from physical mounts and network traffic.
/// Benchmarks are opt-in. No wall-time thresholds in the correctness suite.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_BRIDGE_READ_COST"] != nil))
func finderBridgeReadCost() async throws {
  let count = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_BRIDGE_READ_COST"].flatMap(Int.init))
  try #require((100...10000).contains(count))
  var profile = Profile()
  profile.name = "Read benchmark"
  profile.kind = .demo
  profile.localDisk = false
  profile.readOnly = true
  let storage = try Storage(Account(profile))
  let client = try await NetworkVolume(storage)
  defer { client.stop() }
  let headers = ["User-Agent": "WebDAVFS/3.0.0", "Depth": "0"]
  func request(_ method: String) async throws {
    let result = try await client.call(method, "Leia-me.txt", headers)
    guard result.status == (method == "PROPFIND" ? 207 : 200),
      method != "GET" || result.data == Demo.hello
    else {
      throw Failure("Unexpected loopback response")
    }
  }
  for method in ["HEAD", "GET", "PROPFIND"] {
    for _ in 0..<32 { try await request(method) }
    var times = [UInt64]()
    times.reserveCapacity(count)
    let before = try ProcessSample()
    for _ in 0..<count {
      let start = DispatchTime.now().uptimeNanoseconds
      try await request(method)
      times.append((DispatchTime.now().uptimeNanoseconds - start) / 1000)
    }
    let after = try ProcessSample()
    times.sort()
    print(
      "BRIDGE", method, "count", count, "median_us", times[count / 2], "p95_us",
      times[95 * count / 100],
      "cpu_us", (after.cpu - before.cpu) / Int64(count),
      "footprint_kib", after.memory / 1024)
  }
  let busy = await storage.statistics()
  let before = try ProcessSample()
  try await Task.sleep(for: .seconds(2))
  let after = try ProcessSample()
  let quiet = await storage.statistics()
  #expect(quiet.requests == busy.requests)
  print("BRIDGE idle_cpu_us", after.cpu - before.cpu, "requests", quiet.requests - busy.requests)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MOUNTLY_BRIDGE_PEER_COST"] != nil))
func finderBridgePeerCost() async throws {
  let count = try #require(
    ProcessInfo.processInfo.environment["MOUNTLY_BRIDGE_PEER_COST"].flatMap(Int.init))
  try #require((100...10000).contains(count))
  var profile = Profile()
  profile.name = "Read server"
  profile.kind = .demo
  profile.localDisk = false
  profile.readOnly = true
  let storage = try Storage(Account(profile))
  let client = try await NetworkVolume(storage)
  defer { client.stop() }
  let reuse = ProcessInfo.processInfo.environment["MOUNTLY_BRIDGE_PEER_REUSE"] == "1"
  func exercise(_ method: String, calls: Int) throws {
    let child = Process()
    let input = Pipe()
    child.standardInput = input
    child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    child.arguments = [
      "-I", "-c",
      #"""
      import http.client, sys, time, urllib.parse
      target = urllib.parse.urlsplit(sys.stdin.readline().strip())
      headers = {"Authorization":sys.stdin.readline().strip(),"User-Agent":"WebDAVFS/3.0.0","Depth":"0"}
      method, count, size = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
      if target.hostname != "127.0.0.1" or target.scheme != "http":
          raise SystemExit(2)
      reuse = sys.argv[4] == "1"
      if not reuse:
          headers["Connection"] = "close"
      elapsed = []
      connections = 0
      client = http.client.HTTPConnection("127.0.0.1",target.port,timeout=10)
      for i in range(count):
          start = time.monotonic_ns()
          if client.sock is None:
              connections += 1
          client.request(method,target.path,headers=headers)
          response = client.getresponse()
          body = response.read()
          if response.status != (207 if method == "PROPFIND" else 200):
              raise SystemExit(3)
          if method == "GET" and len(body) != size:
              raise SystemExit(4)
          if not reuse:
              client.close()
          elapsed.append((time.monotonic_ns()-start)//1000)
      client.close()
      elapsed.sort()
      print("PEER",method,count,"median_us",elapsed[count//2],"p95_us",elapsed[count*95//100],
            "connections",connections)
      if connections != ((count+int(sys.argv[5])-1)//int(sys.argv[5]) if reuse else count):
          raise SystemExit(5)
      """#, method, String(calls), String(Demo.hello.count), reuse ? "1" : "0",
      String(LoopbackConnections.limit),
    ]
    try child.run()
    do {
      try client.sendDemoEndpoint(to: input.fileHandleForWriting)
      try input.fileHandleForWriting.close()
    } catch {
      try? input.fileHandleForWriting.close()
      child.waitUntilExit()
      throw error
    }
    child.waitUntilExit()
    try #require(child.terminationStatus == 0)
  }
  let quiet = Int(ProcessInfo.processInfo.environment["MOUNTLY_BRIDGE_PEER_QUIET"] ?? "2") ?? 2
  try #require((2...180).contains(quiet))
  let cold = try ProcessSample()
  print("SERVER initial_kib", cold.memory / 1024)
  for method in ["HEAD", "GET", "PROPFIND"] {
    try exercise(method, calls: 32)
    for run in 1...3 {
      let previous = try ProcessSample()
      try exercise(method, calls: count)
      let sample = try ProcessSample()
      print(
        "SERVER", method, run, "cpu_us", (sample.cpu - previous.cpu) / Int64(count),
        "footprint_kib", sample.memory / 1024)
    }
  }
  let activity = await storage.statistics()
  var before = try ProcessSample()
  var previous = 0
  for second in [2, 10, 30, 60, 90, 120, 180] where second <= quiet {
    try await Task.sleep(for: .seconds(second - previous))
    let after = try ProcessSample()
    print(
      "SERVER idle", second, "cpu_us", after.cpu - before.cpu, "footprint_kib", after.memory / 1024)
    before = after
    previous = second
  }
  let end = await storage.statistics()
  #expect(end.requests == activity.requests)
}
