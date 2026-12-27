import Foundation
import CMount

/// One private folder per upload. A crash never makes the staged file disposable cache.
package struct Journal:Sendable {
    package static let root=URL.applicationSupportDirectory.appendingPathComponent("Mountly/Pending")
    package let folder:URL, file:URL
    package init(id:UUID,path:String,size:Int64?,version:String,base:URL = root)throws {
        let fm=FileManager.default
        folder=base.appendingPathComponent(id.uuidString).appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        file=folder.appendingPathComponent("upload.data")
        do {
            let free=try folder.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0
            guard free>64<<20,(size ?? 0)<Int64(free)-(64<<20) else {throw Failure("Espaço insuficiente no Mac.",507)}
            try record("receiving",path:path,version:version)
            guard fm.createFile(atPath:file.path,contents:nil,attributes:[.posixPermissions:0o600]) else {throw Failure("Falha ao reservar espaço.",507)}
        } catch {try? fm.removeItem(at:folder);throw error}
    }
    package func record(_ state:String,path:String?=nil,version:String="")throws {
        var db:OpaquePointer?,statement:OpaquePointer?
        defer{sqlite3_finalize(statement);sqlite3_close(db)}
        let failure=Failure("Não foi possível atualizar o diário de recuperação.",507)
        guard sqlite3_open(folder.appendingPathComponent("journal.sqlite").path,&db)==SQLITE_OK,
            sqlite3_exec(db,"PRAGMA synchronous=FULL; CREATE TABLE IF NOT EXISTS upload (id INTEGER PRIMARY KEY, state TEXT, path TEXT, version TEXT)",nil,nil,nil)==SQLITE_OK else {throw failure}
        let sql=path == nil ? "UPDATE upload SET state=?1 WHERE id=1" : "INSERT INTO upload VALUES(1,?1,?2,?3)"
        guard sqlite3_prepare_v2(db,sql,-1,&statement,nil)==SQLITE_OK else {throw failure}
        let copy=unsafeBitCast(-1,to:sqlite3_destructor_type.self)
        for (i,text) in (path.map{[state,$0,version]} ?? [state]).enumerated() {
            guard sqlite3_bind_text(statement,Int32(i+1),text,-1,copy)==SQLITE_OK else {throw failure}
        }
        guard sqlite3_step(statement)==SQLITE_DONE else {throw failure}
    }
    package func confirmed()throws {
        try record("confirmed")
        try FileManager.default.removeItem(at:folder)
    }
    package static func pending(_ id:UUID)->[URL] {
        (try? FileManager.default.contentsOfDirectory(at:root.appendingPathComponent(id.uuidString),includingPropertiesForKeys:nil,options:.skipsHiddenFiles)) ?? []
    }
}
