import Foundation
actor Recorder {
    var sent:[(String,String)]=[]
    func add(_ to:String,_ body:String) { sent.append((to,body)) }
    func count() -> Int { sent.count }
    func single() -> (String,String)? { sent.first }
}
@main struct DotSmoke {
    @MainActor static func main() async throws {
        let fm=FileManager.default
        let dir=fm.temporaryDirectory.appendingPathComponent("om-dot-test-"+UUID().uuidString)
        try fm.createDirectory(at:dir,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer {try? fm.removeItem(at:dir)}
        let file=dir.appendingPathComponent("route.json")
        let destination=SpatialDotDestination(recipient:"+15555550123")
        try JSONEncoder().encode(destination).write(to:file)
        try fm.setAttributes([.posixPermissions:0o644],ofItemAtPath:file.path)
        let route=SpatialDotRoute(config:file)
        let recorder=Recorder()
        route.install { to,body in await recorder.add(to,body) }
        precondition(!route.available)
        try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
        route.refresh(); precondition(route.available)
        let id=UUID(),prompt="Synthetic only: quote ' and +15555550124"
        let result:SpatialDotRoute.Result=await withCheckedContinuation { done in
            route.send(prompt:prompt,id:id) { done.resume(returning:$0) }
        }
        if case .submitted=result {} else { preconditionFailure() }
        let sent=await recorder.single()
        precondition(sent?.0==destination.recipient && sent?.1=="Other Mouse request "+id.uuidString+"\n"+prompt)
        let again:SpatialDotRoute.Result=await withCheckedContinuation { done in route.send(prompt:prompt,id:id) { done.resume(returning:$0) } }
        if case .unavailable=again {} else { preconditionFailure() }
        let count=await recorder.count()
        precondition(count==1)
        precondition(!SpatialDotDestination(recipient:"not a number").isValid)
        print("PASS: owner-only route, exact configured recipient, literal message, duplicate throttle; no external send")
    }
}
