import Foundation
@main struct LaunchSmoke {
    static func main() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("om-launch-test-"+UUID().uuidString)
        defer { try? fm.removeItem(at:tmp) }
        try fm.createDirectory(at:tmp,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        let work = tmp.appendingPathComponent("work space")
        try fm.createDirectory(at:work,withIntermediateDirectories:false)
        let stub = tmp.appendingPathComponent("mock agent")
        try "#!/bin/bash\nprintf '%s\\0' \"$@\"\n".write(to:stub,atomically:true,encoding:.utf8)
        try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:stub.path)
        let flag = work.appendingPathComponent("injected")
        let prompt = "Quote ' and \" and newline\n$(touch " + flag.path + ") ; café"
        for host:Harness in [.claude,.codex] {
            let args = SpatialLaunchPlan.arguments(for:host,prompt:prompt)!
            let script = tmp.appendingPathComponent("launch.command")
            let plan = SpatialLaunchPlan(executable:stub,arguments:args,workspace:work,script:script)
            try plan.content.write(to:script,atomically:true,encoding:.utf8)
            try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:script.path)
            let proc = Process(); let pipe = Pipe()
            proc.executableURL = URL(fileURLWithPath:"/bin/bash"); proc.arguments = [script.path]
            proc.standardOutput = pipe
            try proc.run()
            let out = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            precondition(proc.terminationStatus == 0)
            precondition(out == Data((args.joined(separator:"\0")+"\0").utf8))
            precondition(!fm.fileExists(atPath:script.path))
            precondition(!fm.fileExists(atPath:flag.path))
        }
        precondition(SpatialLaunchPlan.arguments(for:.other,prompt:prompt) == nil)
        print("PASS: Claude Code/Codex launch arguments, literal multiline prompt, no shell injection, self-deleting launcher, unsupported route")
    }
}
