// Independent macOS storage prototype. No engine/FFmpeg linkage.
// Root must be a private exclusively managed directory. Process death,
// not power loss; atomic Foundation writes do not certify storage durability.
import Foundation
import Darwin

fileprivate struct B06SpoolIdentity: Equatable, Codable {
    let device:Int64
    let inode:UInt64
    private init(_ info:stat)throws{
        guard (info.st_mode & mode_t(S_IFMT))==mode_t(S_IFREG),info.st_nlink==1 else{
            throw URLError(.cannotRemoveFile)
        }
        device=Int64(info.st_dev);inode=UInt64(info.st_ino)
    }
    static func fromFD(_ fd:Int32)throws->Self{
        var info=stat()
        guard Darwin.fstat(fd,&info)==0 else{throw URLError(.cannotOpenFile)}
        return try Self(info)
    }
    static func fromPath(_ path:String)throws->Self{
        var info=stat()
        guard path.withCString({Darwin.lstat($0,&info)})==0 else{throw URLError(.cannotOpenFile)}
        return try Self(info)
    }
}

private let cap=12*1048576
private let reservation=8388745
private let prefix=65536
private struct Entry:Codable {
    let version:Int
    let name:String
    let reserved:Int
    let identity:B06SpoolIdentity
}
private struct Blocked:Error {let reason:String}
private func require(_ ok:Bool,_ reason:String)throws {
    if !ok {throw Blocked(reason:reason)}
}
private func info(_ path:String)->stat? {
    var s=stat()
    return path.withCString{Darwin.lstat($0,&s)}==0 ? s:nil
}
private func emit(_ state:String,_ fields:[String:Any]=[:]){
    var value=fields;value["state"]=state;value["pid"]=Int(getpid())
    let bytes=try! JSONSerialization.data(withJSONObject:value,options:[.sortedKeys])
    FileHandle.standardOutput.write(bytes+Data([10]))
}
private func park(_ state:String,_ fields:[String:Any])->Never {
    emit(state,fields)
    while true {Darwin.sleep(1)}
}
private func validName(_ name:String)->Bool {
    guard name.hasPrefix("b06-"),let id=UUID(uuidString:String(name.dropFirst(4))) else{return false}
    return name=="b06-"+id.uuidString
}
private func safeFile(_ s:stat)->Bool {
    (s.st_mode & mode_t(S_IFMT))==mode_t(S_IFREG) && s.st_nlink==1 &&
    s.st_uid==getuid() && (s.st_mode & 0o077)==0
}
private func load(_ url:URL)throws->Entry? {
    guard let s=info(url.path) else {
        // An inaccessible manifest must not be interpreted as absent.
        try require(errno==ENOENT,"manifest-stat")
        return nil
    }
    try require(safeFile(s) && s.st_size>0 && s.st_size<=4096,"manifest-type-or-size")
    let file=try FileHandle(forReadingFrom:url);defer{try? file.close()}
    let data=try file.read(upToCount:4097) ?? Data()
    try require(data.count<=4096,"manifest-size")
    let e:Entry
    do {e=try JSONDecoder().decode(Entry.self,from:data)}
    catch {throw Blocked(reason:"manifest-invalid")}
    try require(e.version==1 && validName(e.name) && e.reserved>0 && e.reserved<=cap,"manifest-fields")
    return e
}
private func run()throws{
    try require(CommandLine.arguments.count==3,"arguments")
    let mode=CommandLine.arguments[1],root=URL(fileURLWithPath:CommandLine.arguments[2],isDirectory:true)
    guard let rootInfo=info(root.path) else{throw Blocked(reason:"root-missing")}
    try require((rootInfo.st_mode & mode_t(S_IFMT))==mode_t(S_IFDIR) && rootInfo.st_uid==getuid() && (rootInfo.st_mode & 0o077)==0,"root-not-private")
    let lockPath=root.appendingPathComponent(".lease")
    let fd=lockPath.path.withCString{Darwin.open($0,O_RDWR|O_CREAT|O_NOFOLLOW|O_CLOEXEC,mode_t(0o600))}
    try require(fd>=0,"lease-open")
    defer{_ = Darwin.close(fd)}
    var leaseInfo=stat()
    try require(Darwin.fstat(fd,&leaseInfo)==0 && safeFile(leaseInfo),"lease-type")
    if b06_spool_try_exclusive_lock(fd) != 0 {
        if errno==EWOULDBLOCK {emit("busy");Darwin.exit(21)}
        throw Blocked(reason:"lease-lock")
    }
    let fm=FileManager.default
    let manifest=root.appendingPathComponent("registry.json")
    let entry=try load(manifest)
    let candidates=try fm.contentsOfDirectory(atPath:root.path).filter{$0.hasPrefix("b06-")}
    // An unregistered candidate blocks allocation, never gets deleted.
    if let e=entry {
        try require(candidates.allSatisfy{$0==e.name},"unregistered-candidate")
    } else {try require(candidates.isEmpty,"unregistered-candidate")}
    if mode=="recover" || mode=="unlink-gap" {
        guard let e=entry else{emit("empty",["reserved":0]);return}
        let path=root.appendingPathComponent(e.name)
        guard let s=info(path.path) else{throw Blocked(reason:"registered-path-missing")}
        try require(safeFile(s) && s.st_size>=0 && s.st_size<=Int64(e.reserved),"registered-type-or-size")
        try require((try? B06SpoolIdentity.fromPath(path.path))==e.identity,"identity-mismatch")
        // No external concurrent mutation is allowed in this owned directory.
        try require(path.path.withCString{Darwin.unlink($0)}==0,"unlink-failed")
        if mode=="unlink-gap" {park("unlinked-before-clear",["reserved":e.reserved,"name":e.name])}
        try require(manifest.path.withCString{Darwin.unlink($0)}==0,"manifest-clear-failed")
        emit("recovered",["reserved":0,"released":e.reserved,"name":e.name,"bytes":Int64(s.st_size)])
        return
    }
    try require(mode=="write" || mode=="create-gap","mode")
    try require(entry==nil,"existing-reservation")
    let name="b06-"+UUID().uuidString,path=root.appendingPathComponent(name)
    let bodyFD=path.path.withCString{Darwin.open($0,O_RDWR|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,mode_t(0o600))}
    try require(bodyFD>=0,"spool-create")
    let handle=FileHandle(fileDescriptor:bodyFD,closeOnDealloc:true)
    let id=try B06SpoolIdentity.fromFD(bodyFD)
    if mode=="create-gap" {withExtendedLifetime(handle){park("created-before-register",["name":name])}}
    let e=Entry(version:1,name:name,reserved:reservation,identity:id)
    // Registration is committed before any payload byte is written.
    try JSONEncoder().encode(e).write(to:manifest,options:.atomic)
    try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:manifest.path)
    let data=Data((0..<prefix).map{UInt8(truncatingIfNeeded:($0 &* 31)^($0>>13)^($0>>20))})
    try handle.write(contentsOf:data)
    try handle.synchronize()
    withExtendedLifetime(handle){park("registered-prefix",["reserved":reservation,"bytes":prefix,"name":name])}
}
do {try run()}
catch let error as Blocked {emit("blocked",["reason":error.reason]);Darwin.exit(20)}
catch {emit("error",["message":String(describing:error)]);Darwin.exit(22)}
