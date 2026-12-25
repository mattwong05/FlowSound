import AppKit

if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == MusicAutomationScript.helperArgument {
    // The signed app's short-lived automation child has no menu bar or capture session.
    var error: NSDictionary?
    let source: String?
    if CommandLine.arguments.count == 3 {
        source = NeteaseScriptCommand(rawValue: CommandLine.arguments[2])?.source
    } else if CommandLine.arguments.count == 4, CommandLine.arguments[2] == "qqmusic" {
        source = QQMusicScriptCommand(rawValue: CommandLine.arguments[3])?.source
    } else {
        source = nil
    }
    guard let source, let script = NSAppleScript(source: source) else { exit(1) }
    let result = script.executeAndReturnError(&error)
    if let error {
        let message = (error[NSAppleScript.errorMessage] as? String) ?? error.description
        FileHandle.standardError.write(Data(message.utf8))
        exit(1)
    }
    print(result.stringValue ?? "")
    exit(0)
}

FlowSoundDiagnostics.log("main started")

let app = NSApplication.shared
let delegate = FlowSoundApp()
app.delegate = delegate
app.setActivationPolicy(.accessory)
FlowSoundDiagnostics.log("starting NSApplication.run")
app.run()
