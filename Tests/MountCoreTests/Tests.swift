import Foundation
import Testing
@testable import MountCore

@Test func demo()async throws {
    var p=Profile();p.kind = .demo;p.name="Teste"
    let storage=try Storage(Account(p))
    let file=try await storage.stat("Exemplos/100 GiB.bin")
    let result=try await storage.read("Exemplos/100 GiB.bin",entry:file,at:50<<30,count:1<<20)
    #expect(result.count == 1<<20)
    #expect(try await storage.metrics().0==0)
    await #expect(throws:Failure.self){try await storage.apply(.delete,to:"Leia-me.txt")}
}
@Test func invalidPaths()throws {
    for path in ["../etc","a/./b","bad\nname","a/\0"] { #expect(throws:Failure.self){try pathParts(path)} }
    #expect(throws:Failure.self){try Listing.checked([Entry(name:"x"),Entry(name:"x",directory:true)])}
}
@Test func providers()async throws {
    let env=ProcessInfo.processInfo.environment
    guard let ports=env["MOUNTLY_TEST_PORTS"]?.split(separator:",").compactMap({Int($0)}) else {return}
    for (kind,port) in zip([Provider.sftp,.ftp,.dav,.s3],ports){
        do {
            var p=Profile();p.kind=kind;p.name="Teste";p.port=port;p.host="127.0.0.1"
            p.user="fixture";p.known=env["MOUNTLY_TEST_HOSTS"]!;p.allowPlain=true;p.readOnly=false
            if kind == .s3 {p.bucket="mountly-test";p.root="prefix"}
            let storage=try Storage(Account(p,secret:"test-only"),idleSeconds:1)
            let file=try await storage.stat("Ação 1.txt")
            #expect(file.size==16)
            _=try await storage.list("")
            #expect(try await storage.metrics().0==1)
            #expect(try await storage.read(file.name,entry:file,at:5,count:4)==Data("5678".utf8))
            if p.canWrite {
                if env["MOUNTLY_MOUNT_TEST"]=="1" {try await roundTrip(storage)}
                let temp=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer {try? FileManager.default.removeItem(at:temp)}
                try Data("test".utf8).write(to:temp)
                try await storage.apply(.put(temp,nil),to:"new.txt")
                await #expect(throws:Failure.self){try await storage.apply(.put(temp,nil),to:"new.txt")}
                let written=try await storage.stat("new.txt")
                #expect(written.size==4)
                try await storage.apply(.move("done.txt"),to:"new.txt")
                try await storage.apply(.delete,to:"done.txt")
                try await storage.apply(.mkdir,to:"Example")
                try await storage.apply(.delete,to:"Example")
            }
            try await Task.sleep(for:.milliseconds(1150))
            #expect(try await storage.metrics().1==false)
            _=try await storage.list("")
        } catch {Issue.record("Falha \(kind): \(error)")}
    }
}

@Test(.enabled(if:ProcessInfo.processInfo.environment["MOUNTLY_MOUNT_TEST"]=="1"))
func mountedVolume()async throws {
    var p=Profile();p.kind = .demo;p.name="Mountly-"+UUID().uuidString.prefix(7)
    let bridge=try Bridge(Storage(Account(p)))
    let url=try await Mount.attach(bridge)
    print("Mounted",url.path)
    do {
        let info=try url.resourceValues(forKeys:[.volumeIsLocalKey,.volumeIsReadOnlyKey,.volumeNameKey])
        print("local",info.volumeIsLocal as Any,"readOnly",info.volumeIsReadOnly as Any,"name",info.volumeName as Any)
        let names=try FileManager.default.contentsOfDirectory(atPath:url.path)
        print(names)
        #expect(names.contains("Exemplos"))
        let content=try Data(contentsOf:url.appendingPathComponent("Leia-me.txt"))
        #expect(content==Demo.hello)
        let pdf=try Data(contentsOf:url.appendingPathComponent("Exemplos/Montanha.pdf"))
        #expect(pdf==Demo.pdf)
    } catch {Issue.record(error)}
    try await Mount.detach(url)
    bridge.stop()
    rmdir(url.path)
}

private func roundTrip(_ storage:Storage)async throws {
    let bridge=try Bridge(storage,events:{print("Transfer",$0)})
    let url=try await Mount.attach(bridge)
    do {
        let original=try Data(contentsOf:url.appendingPathComponent("Ação 1.txt"))
        #expect(original.count==16)
        let dest=url.appendingPathComponent("through-"+storage.profile.kind.rawValue+".txt")
        let data=Data("Mountly test".utf8)
        try data.write(to:dest)
        print("Written via",storage.profile.kind)
        storage.refresh()
        let item=try await storage.stat(dest.lastPathComponent)
        #expect(try await storage.read(item.name,entry:item,at:0,count:12)==data)
        try FileManager.default.removeItem(at:dest)
    } catch {Issue.record(error)}
    try await Mount.detach(url)
    bridge.stop()
    rmdir(url.path)
}
