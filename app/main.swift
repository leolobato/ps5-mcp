// PS5 MCP: the macOS hub for capture, input, and the local API.
//
// - Owns the HDMI capture card: preview-layer window, direct audio, <state>/latest.jpg.
// - Owns the only padd connection (TCP 9305); keyboard and every API client feed one merged pad state.
// - Local API on <state>/capture.sock (docs/app-api.md); the MCP server is a thin client of it.
//
// Usage: PS5 [--state-dir DIR] [--video NAME|remoteplay|pbs|file:PATH|synthetic] [--audio NAME|none] [--headless]
//            [--host H] [--port N] [--pbs-port N (PBS builds)] [--features] [--no-auto-assign] [--padd-cli EXE] [--snapshot-fps N]
//            [--frame-diff-log PATH] [--linux-hub SSH-DESTINATION]
//        PS5 --dialog-score IMAGE   (prints the assignment-dialog match score and exits)
//        PS5 --dialog-users IMAGE   (prints the dialog's profile names, left to right, and exits)

import AppKit
import Darwin

struct Config {
    var stateDir = ProcessInfo.processInfo.environment["PS5MCP_STATE"] ?? NSHomeDirectory() + "/.local/state/ps5-mcp"
    var video = UserDefaults.standard.string(forKey: captureVideoKey) ?? ""
    var audio: String? = UserDefaults.standard.string(forKey: captureAudioKey)
    var headless = false
    /// An SSH destination running the Linux hub (docs/linux.md), which then owns capture and padd. Empty: this Mac is
    /// the hub. An absolute path is a Linux hub's capture.sock on this Mac (tests).
    /// --linux-hub, else the one saved in Settings unless --video names a source.
    var linuxHub = ""
    var snapshotFPS = 5.0
    /// A CSV of every frame's difference from the one before, for calibrating the frame meter.
    var frameDiffLog: String?
    /// --host, else PS5_HOST, else the address saved in Settings. No default: see missingHost.
    var host = ProcessInfo.processInfo.environment["PS5_HOST"] ?? ""
    /// Where `host` came from: "--host", "PS5_HOST", "settings" or "none".
    var hostSource = "none"
    var port = PMCP.port
    var firmware = "13.60"
    var homeMethod = ProcessInfo.processInfo.environment["PS5MCP_HOME_METHOD"] ?? "suspend"
    var autoAssign = ProcessInfo.processInfo.environment["PS5MCP_AUTO_ASSIGN"] != "0"
    /// Remote Play asks the console for its on-screen keyboard (MCP type_text). PS5MCP_RP_KEYBOARD=0 turns it off.
    #if PS5MCP_PBS
    /// Nil tries PBSSource.defaultPorts; a chosen port is the only one tried.
    var pbsPort = Int(ProcessInfo.processInfo.environment["PS5MCP_PBS_PORT"] ?? "")
    #endif
    var remotePlayKeyboard = ProcessInfo.processInfo.environment["PS5MCP_RP_KEYBOARD"] != "0"
    /// Baked into Info.plist by the Makefile: the repo (for the padd CLI and its archive) and uv.
    var repo = Bundle.main.object(forInfoDictionaryKey: "PS5MCPRepo") as? String
    var uv = Bundle.main.object(forInfoDictionaryKey: "PS5MCPUV") as? String
    var paddCLI: String?
    var templatePath = ""
    var dialogScore: String?
    var dialogUsers: String?

    init(_ args: [String]) {
        if !host.isEmpty { hostSource = "PS5_HOST" }
        var i = 1
        var videoGiven = false, linuxHubGiven = false
        while i < args.count {
            let value = i + 1 < args.count ? args[i + 1] : ""
            switch args[i] {
            case "--state-dir": stateDir = value; i += 1
            case "--video": video = value; videoGiven = true; i += 1
            case "--audio": audio = value == "none" ? nil : value; i += 1
            case "--snapshot-fps": snapshotFPS = Double(value) ?? 5; i += 1
            case "--frame-diff-log": frameDiffLog = value; i += 1
            case "--host": host = value; hostSource = "--host"; i += 1
            case "--linux-hub": linuxHub = value; linuxHubGiven = true; i += 1
            case "--port": port = UInt16(value) ?? PMCP.port; i += 1
            #if PS5MCP_PBS
            case "--pbs-port": pbsPort = Int(value); i += 1
            #endif
            case "--firmware": firmware = value; i += 1
            case "--repo": repo = value; i += 1
            case "--padd-cli": paddCLI = value; i += 1
            case "--dialog-score": dialogScore = value; i += 1
            case "--dialog-users": dialogUsers = value; i += 1
            case "--headless": headless = true
            case "--no-auto-assign": autoAssign = false
            case "--no-remoteplay-keyboard": remotePlayKeyboard = false
            default: break
            }
            i += 1
        }
        if !linuxHubGiven && !videoGiven { linuxHub = UserDefaults.standard.string(forKey: linuxHubKey) ?? "" }
        if !linuxHub.isEmpty { video = LinuxHubSource.prefix + linuxHub }
        if host.isEmpty, let saved = UserDefaults.standard.string(forKey: savedHostKey), !saved.isEmpty {
            host = saved
            hostSource = "settings"
        }
        templatePath = Bundle.main.path(forResource: "assign-dialog", ofType: "png")
            ?? (repo ?? ".") + "/src/ps5mcp/assets/assign-dialog.png"
    }
}

if CommandLine.arguments.contains("--features") {
    #if PS5MCP_PBS
    print("pbs")
    #endif
    exit(0)
}

let config = Config(CommandLine.arguments)
signal(SIGPIPE, SIG_IGN)

if let path = config.dialogScore ?? config.dialogUsers {
    do {
        let assigner = try Assigner(templatePath: config.templatePath)
        guard let image = loadImage(path) else { throw BadInput("cannot read \(path)") }
        if config.dialogScore != nil { print(String(format: "%.6f", assigner.score(render(image)))) }
        else { assigner.users(render(image)).forEach { print($0) } }
        exit(0)
    } catch {
        say("\(error)")
        exit(1)
    }
}

try? FileManager.default.createDirectory(atPath: config.stateDir, withIntermediateDirectories: true)
// One app per state directory: a second copy (another build, or the one in /Applications) would take over the
// control socket and compete with the first for the console's only padd connection. Show the running one instead.
// The lock closes the gap before a starting copy answers on its socket. The socket check still finds older builds, which
// take no lock. The system drops the lock when the process ends, however it ends.
let ownsAppLock = takeAppLock(config.stateDir + "/app.lock")
let appRequest = config.headless ? #"{"cmd":"status"}"# : #"{"cmd":"show"}"#
var appAnswered = askRunningApp(config.stateDir + "/capture.sock", appRequest) != nil
if !ownsAppLock {
    let deadline = uptimeSeconds() + 20
    while !appAnswered && uptimeSeconds() < deadline {
        usleep(200_000)
        appAnswered = askRunningApp(config.stateDir + "/capture.sock", appRequest) != nil
    }
    if !appAnswered {
        say("Another PS5 MCP is starting for \(config.stateDir) but does not answer; not starting a second one")
        exit(3)
    }
}
if appAnswered {
    say("PS5 MCP is already running for \(config.stateDir); \(config.headless ? "leaving it as it is" : "showing its window")")
    exit(0)
}
// No window restoration: after a crash it would block every launch (headless too) on a "reopen windows?" alert.
UserDefaults.standard.set(true, forKey: "ApplePersistenceIgnoreState")
let hub = Hub(config: config)
let app = NSApplication.shared
let delegate = AppDelegate(hub: hub)
app.delegate = delegate
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT] {
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler { hub.quit() }
    source.resume()
    signalSources.append(source)
}
app.run()
