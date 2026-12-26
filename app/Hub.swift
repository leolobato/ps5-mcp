// The hub: frames, the one padd link, auto-assign, padd start/stop, and the API clients around them.

import AVFoundation
import Foundation

protocol HubUI: AnyObject {
    func setVisible(_ visible: Bool)
    func refresh()
    func willQuit()
    func remotePlayStreamLost(completion: (() -> Void)?)
    func validateCaptureChange() throws
    func restartCapture(video: String, audio: String?) throws
}

final class Hub {
    let config: Config
    private var currentSink: FrameSink
    private let frameDiffLog: FrameDiffLog?
    /// What wants the frame meter on ("overlay", "agent"). It outlives the sink, which is replaced with the source.
    private var frameMeterReasons = Set<String>()
    var sink: FrameSink {
        lock.lock(); defer { lock.unlock() }; return currentSink
    }
    private(set) var captureVideo = ""
    private var remotePlayHostChange: UInt64 = 0
    private(set) var captureGeneration: UInt64 = 0
    private(set) var captureAudio: String?
    private var captureIssueText: String?
    /// Why padd may stay busy after leaving a Linux hub; shown until the next capture change.
    private var handoffIssue: String?
    private(set) var captureIssue: String? {
        get { lock.lock(); defer { lock.unlock() }; return captureIssueText }
        set { lock.lock(); captureIssueText = newValue; lock.unlock() }
    }
    let remotePlayCredentials = RemotePlayCredentialStore()
    let controller: PadController
    let padd: PaddRunner
    let lease = Lease()
    private var currentSource: FrameSource?
    var source: FrameSource! {
        get { lock.lock(); defer { lock.unlock() }; return currentSource }
        set { lock.lock(); currentSource = newValue; lock.unlock() }
    }
    weak var ui: HubUI?
    /// A `show` or `hide` that came before the window existed. Main thread.
    var visibilityRequest: Bool?
    private(set) var assigner: Assigner?
    private(set) var visible = false

    private let lock = NSLock()
    private var connections: [Int: Connection] = [:]
    private var nextID = 0
    private var noticeText: String?
    private let recorderLock = NSLock()
    private var activeRecorder: InputRecorder?
    /// Events go out in order, off the controller's lock.
    private let events = DispatchQueue(label: "events")
    /// One Remote Play input request (PS button, keyboard) at a time; `remoteButtonsHeld` is under `lock`.
    private let remoteInput = NSLock()
    private var remoteButtonsHeld = false
    /// What the person asked for: the users of controllers 2 and up, and the user input drives (nil: controller 1).
    /// Kept in `<state>/controllers` and restored after every reconnect (a restarted padd has only controller 1).
    private var wantUsers: [Int32] = []
    private var wantActiveUser: Int32?
    /// Counts saved choices, so a restore in progress notices that someone changed the controllers.
    private var controllersChanged = 0
    /// Set by `askOnNextRestore`: a restore that starts before this uptime leaves its dialogs to the person.
    private var askOnRestoreUntil = 0.0
    /// The controller whose dialog the person was asked to answer, while that wait runs.
    private var askingPadNow: Int?
    /// What the pad is sent while a person answers a dialog (nil: nobody is asked), for `PickWatch`. Its own lock:
    /// the controller reports each change with its lock held.
    private let askCond = NSCondition()
    private var askInputs: [(at: Double, state: PadState)]?
    /// One "Who's using this controller?" at a time: a second answer would land in the first one's dialog.
    private let assignQueue = DispatchQueue(label: "auto-assign")
    /// Every profile padd has reported signed in, kept in `<state>/known-users`: a new controller can sign one in
    /// when nobody else is signed in (padd only lists signed-in users).
    private var knownUsersNow: [Int32: String] = [:]
    private var padsNow: Pads?
    private var loginUsersNow: LoginUsers?

    var stateDir: String { config.stateDir }
    var socketPath: String { config.stateDir + "/capture.sock" }
    /// The inode of the socket this app bound, so quitting removes only its own socket file.
    var boundSocket: ino_t?

    init(config: Config) {
        self.config = config
        frameDiffLog = config.frameDiffLog.flatMap { FrameDiffLog(path: $0) }
        if let path = config.frameDiffLog, frameDiffLog == nil { say("cannot write the frame diff log at \(path)") }
        currentSink = FrameSink(path: config.stateDir + "/latest.jpg", fps: config.snapshotFPS, diffLog: frameDiffLog)
        controller = PadController(host: config.host, port: config.port)
        padd = PaddRunner(config: config)
        padd.hub = self
        if config.host.isEmpty { noticeText = missingHost }
        else if padd.cli.isEmpty, let repo = config.repo {
            noticeText = "padd Start/Stop and Install are off: \(repo) is gone. Rebuild the app with make from the checkout."
        }
        do {
            assigner = try Assigner(templatePath: config.templatePath)
        } catch {
            say("auto-assign disabled: \(error)")
        }
        controller.onState = { [weak self] state, at in
            self?.recorder?.note(state, at: at)
            self?.noteAskInput(state, at: at)
            self?.events.async { self?.broadcast("state", ["t": at, "state": state.json]) }
        }
        controller.onStatus = { [weak self] in self?.statusChanged() }
        controller.onAgentInputCancelled = { [weak self] in self?.cancelRemoteButtons() }
        lease.onChange = { [weak self] in self?.statusChanged() }
        if let data = FileManager.default.contents(atPath: config.stateDir + "/controllers"),
           let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            wantUsers = (saved["users"] as? [Int] ?? []).map { Int32($0) }
            wantActiveUser = (saved["active_user"] as? Int).map { Int32($0) }
            // As saved before padd 1.9, with one extra controller.
            if saved["second"] as? Bool == true, let user = saved["user"] as? Int {
                wantUsers = [Int32(user)]
                wantActiveUser = saved["active"] as? Int == 2 ? Int32(user) : nil
            }
        }
        if let data = FileManager.default.contents(atPath: config.stateDir + "/known-users"),
           let saved = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            for (id, name) in saved { if let id = Int32(id) { knownUsersNow[id] = name } }
        }
        controller.onConnected = { [weak self] link in self?.restoreControllers(link) }
    }

    /// Creates the frame source, the API and the padd link. The UI starts the source once the preview layer is
    /// attached: starting a capture session while a preview layer joins it crashes AVFoundation.
    func start() {
        configureCapture(video: config.video, audio: config.audio)
        serveApi()
        controller.start()
    }

    /// Called on the main thread after the previous source and preview have been stopped and detached.
    func configureCapture(video: String, audio: String?) {
        #if !PS5MCP_PBS
        // Saved by a build with PBS, or asked for by name or through the API: this build has no such source.
        var video = video, audio = audio
        if video == "pbs" {
            let remembered = CaptureDevices.resolve(nil, in: CaptureDevices.video, remembered: CaptureDevices.rememberedVideo)
            let card = remembered ?? CaptureDevices.video.first { $0.deviceType == .external }
            video = card?.uniqueID ?? ""
            if remembered != nil {  // keeps its audio choice, No audio included
                audio = CaptureDevices.resolve(nil, in: CaptureDevices.audio, remembered: CaptureDevices.rememberedAudio)?.uniqueID
            } else {
                audio = card.flatMap { card in
                    CaptureDevices.audio.first { $0.localizedName == card.localizedName }?.uniqueID
                }
            }
            say("this build has no PBS source (make app PBS=1); using \(card?.localizedName ?? "no capture device")")
        }
        #endif
        captureGeneration &+= 1
        let linux = video.hasPrefix(LinuxHubSource.prefix)
        controller.setInputBlock(video == "remoteplay" ? "Remote Play is not delivering video; reconnect before sending input."
            : linux ? Self.linuxInput : nil)
        // The console accepts one padd client, and the Linux hub is it.
        if captureVideo.hasPrefix(LinuxHubSource.prefix) { dropUpstreams() }  // claims there end with the switch
        if linux { controller.pause("linux", reason: Self.linuxInput, title: "Linux hub") } else { controller.resume("linux") }
        controller.setKeyForward(nil)
        captureVideo = video
        captureAudio = audio
        captureIssue = nil
        sink.invalidate()
        lock.lock()
        currentSink = FrameSink(path: stateDir + "/latest.jpg", fps: config.snapshotFPS, diffLog: frameDiffLog)
        currentSink.setFrameMeter(reasons: frameMeterReasons, supported: Self.frameMeterSupported(video))
        lock.unlock()
        try? FileManager.default.removeItem(atPath: stateDir + "/latest.jpg")
        switch video {
        case "":
            source = UnavailableSource()
            captureIssue = "Choose a capture device in Settings (⌘,)."
        case "remoteplay":
            captureAudio = "remoteplay"
            do {
                if let credentials = try remotePlayCredentials.load(host: host) {
                    let targetHost = host, token = captureGeneration
                    let authorizeLease = lease.recoveryAuthorization()
                    let admission = RemotePlayAdmission(authorizeMutation: { [weak self] in
                        guard let self, self.host == targetHost, self.captureGeneration == token,
                              self.captureVideo == "remoteplay" else {
                            throw RemotePlaySetupError("Capture changed. The previous Remote Play operation was canceled.")
                        }
                        try authorizeLease()
                    })
                    let remote = RemotePlaySource(host: host, credentials: credentials, sink: sink, admission: admission,
                                                  enableKeyboard: config.remotePlayKeyboard)
                    remote.onStatus = { [weak self, weak remote] status in
                        guard let self, let remote, self.source === remote else { return }
                        self.captureIssue = status.issue
                        self.controller.setInputBlock(status.videoReady && status.phase == .streaming ? nil
                            : "Remote Play is not delivering video; reconnect before sending input.")
                        self.statusChanged()
                    }
                    remote.onStreamLost = { [weak self, weak remote] finalized in
                        guard let self, let remote, self.source === remote else { finalized(); return }
                        self.controller.releaseAll()
                        if let ui = self.ui { ui.remotePlayStreamLost(completion: finalized) }
                        else { finalized() }
                    }
                    source = remote
                } else {
                    source = UnavailableSource()
                    captureIssue = "Set up Remote Play in Settings (⌘,)."
                }
            } catch {
                source = UnavailableSource()
                captureIssue = error.localizedDescription
            }
        #if PS5MCP_PBS
        case "pbs":
            captureAudio = "pbs"
            if host.isEmpty {
                source = UnavailableSource()
                captureIssue = missingHost
            } else {
                let pbs = PBSSource(host: host, ports: config.pbsPort.map { [$0] } ?? PBSSource.defaultPorts, sink: sink)
                pbs.onStatus = { [weak self, weak pbs] status in
                    guard let self, let pbs, self.source === pbs else { return }
                    self.captureIssue = status.issue
                    self.statusChanged()
                }
                pbs.onStreamLost = { [weak self, weak pbs] saved in
                    guard let self, let pbs, self.source === pbs, let ui = self.ui else { saved(); return }
                    ui.remotePlayStreamLost(completion: saved)
                }
                source = pbs
            }
        #endif
        case let video where linux:
            captureAudio = nil
            let remote = LinuxHubSource(target: String(video.dropFirst(LinuxHubSource.prefix.count)), stateDir: stateDir, sink: sink)
            remote.onStatus = { [weak self, weak remote] status in
                guard let self, let remote, self.source === remote else { return }
                self.captureIssue = status.issue.map { "Linux hub: \($0)" }
                self.statusChanged()
            }
            controller.setKeyForward { [weak remote] in remote?.human($0) }
            source = remote
        case "synthetic":
            source = SyntheticSource(sink: sink)
        case let video where video.hasPrefix("file:"):
            source = FileSource(path: String(video.dropFirst(5)), sink: sink)
        default:
            do {
                // A card that came back with a new unique ID is found by the name it last captured under.
                let resolvedVideo = CaptureDevices.resolve(video, in: CaptureDevices.video,
                                                           remembered: CaptureDevices.rememberedVideo)?.uniqueID ?? video
                let resolvedAudio = audio.flatMap { audio in
                    CaptureDevices.resolve(audio, in: CaptureDevices.audio,
                                           remembered: CaptureDevices.rememberedAudio)?.uniqueID ?? audio
                }
                let camera = try CameraSource(video: resolvedVideo, audio: resolvedAudio, sink: sink)
                CaptureDevices.remember(video: camera.device, audio: camera.mic)
                source = camera
            } catch {
                source = UnavailableSource()
                // The UI is still being built; publish the notice on its first refresh.
                captureIssue = "Capture unavailable: \(error.localizedDescription). Reconnect the capture card, then use Apply & Restart Capture in Settings."
            }
        }
        if let camera = source as? CameraSource {
            camera.onError = { [weak self, weak camera] message in
                guard let self, let camera, self.source === camera else { return }
                self.captureIssue = message
                self.statusChanged()
            }
        }
        if captureIssue == nil { captureIssue = handoffIssue }
        if let captureIssue { say(captureIssue) }
    }

    // MARK: clients

    func register(_ fd: Int32) -> Connection {
        lock.lock()
        nextID += 1
        let conn = Connection(fd: fd, id: nextID)
        conn.keys = KeyInput(source: "api\(nextID)", controller: controller) { [weak self] in self?.keyCommand($0) }
        connections[conn.id] = conn
        lock.unlock()
        return conn
    }

    /// A client is gone: its claim, agent layers and held keys are released, the rest keeps working.
    func unregister(_ conn: Connection) {
        lock.lock()
        connections.removeValue(forKey: conn.id)
        lock.unlock()
        conn.takeUpstream()?.close()
        lease.unclaim(conn: conn.id)
        lease.forget(conn: conn.id)
        for layer in conn.allLayers() { controller.release(client: layer) }
        conn.keys.drop()
        conn.closeNow()
    }

    func allConnections() -> [Connection] { lock.lock(); defer { lock.unlock() }; return Array(connections.values) }

    func broadcast(_ event: String, _ body: [String: Any]) {
        lock.lock()
        let targets = connections.values.filter { $0.wants(event) }
        lock.unlock()
        guard !targets.isEmpty else { return }
        var message = body
        message["event"] = event
        for conn in targets { conn.send(message) }
    }

    func statusChanged() {
        events.async { [weak self] in
            guard let self else { return }
            self.broadcast("status", self.status())
        }
        DispatchQueue.main.async { self.ui?.refresh() }
    }

    func setVisible(_ visible: Bool) { lock.lock(); self.visible = visible; lock.unlock() }

    var notice: String? {
        get { lock.lock(); defer { lock.unlock() }; return noticeText ?? captureIssueText }
        set {
            lock.lock(); noticeText = newValue; lock.unlock()
            if let newValue { say(newValue) }
            statusChanged()
        }
    }

    /// The window's recording: every change of the merged state (keyboard and agents) while it is set.
    var recorder: InputRecorder? {
        get { recorderLock.lock(); defer { recorderLock.unlock() }; return activeRecorder }
        set { recorderLock.lock(); activeRecorder = newValue; recorderLock.unlock() }
    }

    /// The console address in use (Settings can change it while the app runs).
    var host: String { controller.host }

    /// Saves `host` for the next launches and reconnects to it now.
    func setHost(_ host: String) {
        UserDefaults.standard.set(host, forKey: savedHostKey)
        say("console address set to \(host)")
        remotePlayHostChange &+= 1
        let generation = remotePlayHostChange
        if captureVideo == "remoteplay" {
            controller.setInputBlock("Remote Play is not delivering video; reconnect before sending input.")
            controller.releaseAll()
            source?.stop()
            sink.invalidate()
        }
        controller.setHost(host)
        #if PS5MCP_PBS
        if captureVideo == "pbs" { pbsHostChanged(host) }
        #endif
        if captureVideo == "remoteplay" {
            ui?.remotePlayStreamLost { [weak self] in
                guard let self, self.remotePlayHostChange == generation,
                      self.captureVideo == "remoteplay", self.host == host else { return }
                do { try self.ui?.restartCapture(video: "remoteplay", audio: "remoteplay") }
                catch { self.captureIssue = "Remote Play stopped after host change: \(error.localizedDescription)" }
            }
        }
        if notice == missingHost { notice = nil }
        statusChanged()
    }

    static let assignNoticePrefix = "The PS5 asks"
    private var assignCheckRunning = false
    /// The request being watched: the dialog can reach the video after the request, so it ends only once it was seen.
    private var assignWatch: (notice: String?, seen: Bool, since: Double) = (nil, false, 0)

    /// Someone answered the dialog on the console: stop asking. Only with a live picture, since no video proves nothing.
    func clearAnsweredAssignNotice() {
        lock.lock(); let busy = assignCheckRunning; assignCheckRunning = true; lock.unlock()
        guard !busy else { return }
        let asked = notice
        DispatchQueue.global().async { [self] in
            defer { lock.lock(); assignCheckRunning = false; lock.unlock() }
            guard let assigner, sink.frameAge >= 0, sink.frameAge < 2, let frame = sink.latestBuffer() else { return }
            let open = assigner.score(frame) >= Assigner.minScore
            lock.lock()
            if assignWatch.notice != asked { assignWatch = (asked, false, uptimeSeconds()) }
            if open { assignWatch.seen = true }
            // Answered before a frame showed it: give up after a while rather than ask forever.
            let over = !open && (assignWatch.seen || uptimeSeconds() - assignWatch.since > 30)
            let unchanged = noticeText == asked
            if over && unchanged { noticeText = nil }
            lock.unlock()
            guard over else { return }
            if unchanged { statusChanged() }
        }
    }

    #if PS5MCP_PBS
    private func pbsHostChanged(_ host: String) {
        if let pbs = source as? PBSSource { pbs.setHost(host); return }
        do { try ui?.restartCapture(video: "pbs", audio: "pbs") }  // no address until now: the source did not exist
        catch { captureIssue = "PBS stopped after host change: \(error.localizedDescription)" }
    }

    private var pbsJSON: Any { (source as? PBSSource)?.json as Any? ?? NSNull() }
    /// PBS's message, also before the first frame, when the frame age is not a number of seconds yet.
    var pbsIssue: String? { (source as? PBSSource)?.status.issue }
    var pbsSummary: String? { (source as? PBSSource)?.status.summary }
    #else
    private var pbsJSON: Any { NSNull() }
    var pbsIssue: String? { nil }
    var pbsSummary: String? { nil }
    #endif

    /// Takes the console from an agent that will not let go: the next in the queue gets it, and the evicted
    /// connection's held input is released. `client` limits it to that holder (the one the user confirmed).
    /// Returns the evicted holder's client name.
    @discardableResult
    func forceRelease(client: String? = nil) -> String? {
        guard let holder = lease.forceRelease(client: client) else { return nil }
        lock.lock()
        let conn = connections[holder.conn]
        lock.unlock()
        for layer in conn?.allLayers() ?? [] { controller.release(client: layer) }
        return holder.client
    }

    var clientCount: Int { lock.lock(); defer { lock.unlock() }; return connections.count }

    /// The process behind API connection `conn`, while it is connected.
    func clientPID(conn: Int) -> pid_t? { lock.lock(); defer { lock.unlock() }; return connections[conn]?.peerPID }

    /// Network sources are a compressed stream: whether a frame repeats says nothing about the game.
    private static func frameMeterSupported(_ video: String) -> Bool {
        video != "remoteplay" && video != "pbs" && !video.hasPrefix(LinuxHubSource.prefix)
    }

    static let linuxInput = "The Linux hub owns the controller: agents and this window's keys reach it through this app."

    /// Leaving a Linux hub for this Mac's own padd link: the hub must let go of padd first (padd takes one client),
    /// and stay off it. Runs while the hub is still reachable.
    func prepareCaptureChange(to video: String) {
        handoffIssue = nil
        guard let linux = linuxHub, !video.hasPrefix(LinuxHubSource.prefix) else { return }
        if let problem = linux.releasePadd() {
            handoffIssue = "The Linux hub at \(linux.target) did not release padd (\(problem)). Stop it there, or this Mac "
                + "cannot connect to padd."
            say(handoffIssue!)
        }
    }

    /// The window's console commands go to whichever hub holds padd.
    func consoleCommand(_ op: String, _ arg: String) throws -> Int32 {
        if let linux = linuxHub { return try linux.command(op, arg) }
        return try command(op, arg, link: controller.currentLink())
    }

    /// The Linux hub in use instead of this Mac, if any.
    var linuxHub: LinuxHubSource? { source as? LinuxHubSource }

    var frameMeterSupported: Bool { Self.frameMeterSupported(captureVideo) }

    func setFrameMeter(_ reason: String, on: Bool) {
        let supported = frameMeterSupported
        lock.lock(); defer { lock.unlock() }
        if on { frameMeterReasons.insert(reason) } else { frameMeterReasons.remove(reason) }
        currentSink.setFrameMeter(reasons: frameMeterReasons, supported: supported)
    }

    /// Blocks for the period. Its own reason keeps the meter on, and leaves anyone else's meter running afterwards.
    func measureFrameRate(seconds: Double) -> FrameMeterSummary {
        let reason = "measure-\(UUID().uuidString)"
        setFrameMeter(reason, on: true)
        defer { setFrameMeter(reason, on: false) }
        return sink.measureFrames(seconds: seconds, patience: 3)
    }

    func status() -> [String: Any] {
        let link = controller.status()
        lock.lock()
        let shown = visible, clients = connections.count, note = noticeText ?? captureIssueText
        let sink = currentSink, source = currentSource
        lock.unlock()
        var result: [String: Any] = ["ok": true, "api": apiVersion, "version": AppVersion.short, "build": AppVersion.build, "pid": Int(getpid()), "frames": sink.frames, "preview_frames": sink.previewFrames, "frame_age": sink.frameAge,
                "frame_meter": sink.frameMeterReading()?.json as Any? ?? NSNull(),
                "visible": shown, "now": uptimeSeconds(), "source": source?.name ?? "none", "clients": clients,
                "pad": link.json, "title": link.title, "notice": note ?? NSNull(), "padd": padd.json,
                "remote_play": (source as? RemotePlaySource)?.json as Any? ?? (captureVideo == "remoteplay"
                    ? RemotePlayStatus(phase: .setupNeeded, issue: note).json : NSNull()),
                "pbs": pbsJSON,
                "linux_hub": (source as? LinuxHubSource)?.json as Any? ?? NSNull(),
                "auto_assign": config.autoAssign && assigner != nil, "camera": cameraPermission, "lease": lease.json,
                "controllers": controllersJSON, "login_users": loginUsers?.json as Any? ?? NSNull()]
        // The console side is the Linux hub's: its padd link, controllers and users, as of its last status.
        if let remote = (source as? LinuxHubSource)?.status.remote {
            for key in ["pad", "controllers", "login_users", "pong"] { result[key] = remote[key] ?? NSNull() }
        }
        return result
    }

    var cameraPermission: String {
        guard source is CameraSource else { return "not needed" }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return "granted"
        case .denied, .restricted: return "denied"
        default: return "not asked yet"
        }
    }

    // MARK: console commands

    /// How long padd may take to answer a console command; launching a title can take several seconds.
    static let commandTimeout = 30.0

    func command(_ op: String, _ arg: String, link: PadLink) throws -> Int32 {
        let timeout = Hub.commandTimeout
        switch op {
        case "home":
            let method = arg.isEmpty ? config.homeMethod : arg
            guard PMCP.homeMethods.contains(method) else {
                throw BadInput("method must be one of \(PMCP.homeMethods.joined(separator: ", "))")
            }
            return try link.command(.home, method, timeout: timeout)
        case "close":
            return try link.command(.close, timeout: timeout)
        case "launch":
            guard !arg.isEmpty else { throw BadInput("launch needs a title id") }
            return try link.command(.launch, arg, timeout: timeout)
        case "uninstall":
            guard link.hello.flags & PMCP.flagUninstall != 0 else {
                throw BadInput("this padd cannot uninstall; deploy padd 1.3 or later")
            }
            guard arg.count == 9 else { throw BadInput("uninstall needs a title id such as PPSA01234") }
            return try link.command(.uninstall, arg, timeout: timeout)
        case "second_pad":
            // Its old meaning, for older MCP servers: there is one added controller, number 2.
            let parts = arg.split(separator: " ").map(String.init)
            if parts == ["disconnect"] { return try disconnectPad(link, pad: 2) }
            guard parts.first == "connect", parts.count <= 2 else {
                throw BadInput("second_pad needs connect, connect <user id> or disconnect")
            }
            if pads?.connected.contains(2) == true { return try selectPad(2, link: link) }
            guard parts.count == 2 else { return try connectPad(link) }
            guard let user = Int32(parts[1]), user > 0 else { throw BadInput("not a user id: \(parts[1])") }
            return try connectPad(link, user: user)
        case "pad":
            let parts = arg.split(separator: " ").map(String.init)
            if parts.first == "disconnect", parts.count <= 2 {
                guard parts.count == 1 else {
                    guard let pad = Int(parts[1]), (2...Hub.maxControllers).contains(pad) else {
                        throw BadInput("not an added controller: \(parts[1])")
                    }
                    return try disconnectPad(link, pad: pad)
                }
                return try disconnectPad(link, pad: nil)
            }
            // A last "ask": the person answers the dialog, as the window's + does when users are picked by hand.
            let ask = parts.first == "connect" && parts.count > 1 && parts.last == "ask"
            let connect = ask ? Array(parts.dropLast()) : parts
            guard connect.first == "connect", connect.count <= 2 else {
                throw BadInput("pad needs connect, connect <user id>, disconnect or disconnect <controller>")
            }
            if connect.count == 1 { return try connectPad(link, ask: ask) }
            guard let user = Int32(connect[1]), user > 0 else { throw BadInput("not a user id: \(connect[1])") }
            return try connectPad(link, user: user, ask: ask)
        case "select_pad":
            guard let pad = Int(arg), (1...Hub.maxControllers).contains(pad) else {
                throw BadInput("select_pad needs 1 to \(Hub.maxControllers)")
            }
            return try selectPad(pad, link: link)
        default:
            throw BadInput("op must be home, close, launch, uninstall, pad or select_pad")
        }
    }

    // MARK: controllers
    //
    // padd runs controller 1 for the foreground user and, on request, up to three more for other signed-in users.
    // Keyboard, API and MCP input drive the selected one. A new controller shows "Who's using this controller?", which
    // only that controller can answer, so connecting one selects it. Then auto-assign answers with it, or the person
    // does with the keyboard (`pickByHand`, for what they start in the window).
    static let maxControllers = 4

    /// The window's choice (Settings, Controllers menu): the person picks the user for a controller they add and for
    /// the padd they start, and the app presses nothing there. Agents' requests are still answered by the app.
    var pickByHand: Bool {
        get { UserDefaults.standard.bool(forKey: pickUserByHandKey) }
        set { UserDefaults.standard.set(newValue, forKey: pickUserByHandKey) }
    }

    /// The person answers the dialogs of the next (re)connect: they started padd from the window, picking by hand, or
    /// the link dropped while they were answering. It lapses, so a much later start is not left waiting for them.
    func askOnNextRestore() { lock.lock(); askOnRestoreUntil = uptimeSeconds() + 600; lock.unlock() }

    /// The controller whose dialog the person is answering (nil: none). No other controller is added meanwhile: the
    /// console shows one dialog at a time, and input would go to the new controller, which cannot answer this one.
    var askingPad: Int? { lock.lock(); defer { lock.unlock() }; return askingPadNow }

    /// Asks the person to answer controller `pad`'s dialog. The window shows it until the dialog is gone.
    private func pickNotice(_ pad: Int, user: String?) -> String {
        "\(Hub.assignNoticePrefix) \"Who's using this controller?\" for controller \(pad): pick \(user ?? "the user") "
            + "with the arrow keys and Enter in this window."
    }

    /// The controllers as padd last reported them (nil before padd 1.7 or before the first answer).
    var pads: Pads? { lock.lock(); defer { lock.unlock() }; return padsNow }

    /// Who is signed in, as padd last reported it (nil before padd 1.7 or before the first answer).
    var loginUsers: LoginUsers? { lock.lock(); defer { lock.unlock() }; return loginUsersNow }

    /// Asks padd who is signed in and how the controllers are now; the window calls it with its ping, so sign-ins
    /// and a new foreground user show.
    func refreshLoginUsers(_ link: PadLink) {
        let users = try? link.getUsers()
        let pads = try? link.getPads()
        lock.lock()
        loginUsersNow = users
        padsNow = pads
        var known = knownUsersNow
        for user in users?.users ?? [] where !user.name.isEmpty { known[user.id] = user.name }
        let changed = known != knownUsersNow
        knownUsersNow = known
        lock.unlock()
        if changed, let data = try? JSONSerialization.data(withJSONObject: Dictionary(uniqueKeysWithValues:
            known.map { (String($0.key), $0.value) }), options: .sortedKeys) {
            try? data.write(to: URL(fileURLWithPath: stateDir + "/known-users"), options: .atomic)
        }
    }

    /// Signed-in users with no controller yet, who a new controller can be for, excluding the foreground user.
    var availableUsers: [(id: Int32, name: String)] {
        guard let users = loginUsers, users.status == 0 else { return [] }
        let taken = pads?.extraUsers ?? []
        return users.users.filter { $0.id != users.foreground && !taken.contains($0.id)
            && pads?.userIDs.first != $0.id }
    }

    /// Profiles seen signed in before that are not signed in now: who a new controller can sign in.
    var signedOutUsers: [(id: Int32, name: String)] {
        lock.lock(); defer { lock.unlock() }
        let signedIn = Set(loginUsersNow?.users.map(\.id) ?? [])
        return knownUsersNow.filter { !signedIn.contains($0.key) }.map { ($0.key, $0.value) }.sorted { $0.name < $1.name }
    }

    /// A controller's user name, from the signed-in users.
    func controllerName(_ pad: Int) -> String? {
        guard let pads, let users = loginUsers, pad >= 1, pad <= pads.capacity, pads.handles[pad - 1] >= 0 else { return nil }
        let id = pads.userIDs[pad - 1]
        lock.lock(); let known = knownUsersNow[id]; lock.unlock()
        return users.users.first { $0.id == id }.map(LoginUsers.label) ?? known
    }

    private var controllersJSON: [String: Any] {
        guard let pads else { return ["active": 1, "second": false, "supported": false, "max": 1] }
        let list: [[String: Any]] = pads.connected.map {
            ["controller": $0, "handle": Int(pads.handles[$0 - 1]), "user_id": Int(pads.userIDs[$0 - 1]),
             "user_name": controllerName($0) as Any? ?? NSNull()]
        }
        let available = availableUsers.map { ["user_id": Int($0.id), "name": $0.name] }
        let known = signedOutUsers.map { ["user_id": Int($0.id), "name": $0.name] }
        return ["active": pads.active, "second": pads.extraConnected, "supported": true, "max": pads.capacity,
                "list": list, "available": available, "signed_out": known]
    }

    /// Keeps what padd reports as the person's choice.
    private func saveControllers() {
        lock.lock()
        guard let pads = padsNow else { lock.unlock(); return }
        controllersChanged &+= 1
        wantUsers = pads.extraUsers
        let activeUser = pads.userIDs[pads.active - 1]
        wantActiveUser = pads.active == 1 || activeUser <= 0 ? nil : activeUser
        var saved: [String: Any] = ["users": wantUsers.map { Int($0) }]
        if let user = wantActiveUser { saved["active_user"] = Int(user) }
        lock.unlock()
        if let data = try? JSONSerialization.data(withJSONObject: saved, options: .sortedKeys) {
            try? data.write(to: URL(fileURLWithPath: stateDir + "/controllers"), options: .atomic)
        }
    }

    private func requirePads(_ link: PadLink) throws {
        guard link.hello.flags & PMCP.flagPads != 0 else {
            throw BadInput("this padd has one controller; update padd for more")
        }
    }

    /// Input goes to controller `pad` from now on; padd releases the others. Returns padd's status (0, or ENOENT when
    /// that controller is not connected). `save`: false while a restore is still bringing the saved choice back.
    func selectPad(_ pad: Int, link: PadLink, save: Bool = true) throws -> Int32 {
        try requirePads(link)
        controller.release(client: "auto-assign")  // a press in flight would land on the other controller
        let status = try link.padsCommand(.selectPad, String(pad), timeout: Hub.commandTimeout)
        refreshLoginUsers(link)
        if status == 0 {
            if save { saveControllers() }
            say("controller \(pad): \(link.hello.userName ?? "?") · \(link.hello.userID)")
        }
        statusChanged()
        return status
    }

    /// Adds a controller for the next signed-in user (or `user`) and selects it. Auto-assign then answers its dialog,
    /// also for a user who is not signed in: the picker opens on the first profile, not on that user, and Cross on the
    /// user's own profile signs them in. `ask`: the person answers with the keyboard instead, and the window says so.
    /// Returns padd's status (ENOENT: nobody else is signed in; ENOSPC: none free; nothing changes).
    func connectPad(_ link: PadLink, user: Int32? = nil, ask: Bool = false) throws -> Int32 {
        try requirePads(link)
        if let asking = askingPad {
            throw BadInput("The PS5 still asks who is using controller \(asking): answer that first.")
        }
        assignQueue.sync {}  // the previous controller's dialog first: the console shows one at a time
        controller.release(client: "auto-assign")
        let before = Set(pads?.connected ?? [])
        let status = try link.padsCommand(.pad, user.map { "connect \($0)" } ?? "connect", timeout: Hub.commandTimeout)
        refreshLoginUsers(link)
        guard status == 0 else { statusChanged(); return status }
        let added = pads?.connected.first { !before.contains($0) }
        // Already connected: a user's controller is selected. padd before 1.9 also answers 0 with its one extra pad taken.
        guard let pad = added ?? user.flatMap({ pads?.controller(forUser: $0) }) else { statusChanged(); return 28 }
        saveControllers()
        let selected = try selectPad(pad, link: link)
        guard selected == 0, added != nil else { return selected }
        if ask {
            let asked = pickNotice(pad, user: controllerName(pad))
            notice = asked
            lock.lock(); askingPadNow = pad; lock.unlock()  // from now, not from when the queue gets to it
            assignQueue.async { [weak self] in _ = self?.askPerson(link, pad: pad, announced: asked, save: true) }
        } else if config.autoAssign {
            assignQueue.async { [weak self] in self?.autoAssign(link, pad: pad) }
        } else {
            notice = pickNotice(pad, user: controllerName(pad))
        }
        return selected
    }

    /// Removes controller `pad` (nil: the highest one). If input was going to it, it goes back to controller 1.
    func disconnectPad(_ link: PadLink, pad: Int?) throws -> Int32 {
        try requirePads(link)
        controller.release(client: "auto-assign")
        // Before padd 1.9 there is one added controller, and "disconnect" takes no number.
        let numbered = (pads?.capacity ?? 0) > 2
        let status = try link.padsCommand(.pad, numbered ? pad.map { "disconnect \($0)" } ?? "disconnect" : "disconnect",
                                          timeout: Hub.commandTimeout)
        refreshLoginUsers(link)
        if status == 0 { saveControllers() }
        statusChanged()
        return status
    }

    /// After a (re)connect: answer controller 1's dialog, then bring back the other controllers and the selection, one
    /// dialog at a time. padd keeps its controllers while it runs, so an app restart finds them as they were; a padd
    /// restart has only controller 1, and numbers follow the order of the saved users. If someone changes the
    /// controllers meanwhile, their choice stands and the restore stops. So does it when the person, asked to answer a
    /// dialog (`askOnNextRestore`), leaves it open: the next controller's dialog would wait behind it.
    private func restoreControllers(_ link: PadLink) {
        refreshLoginUsers(link)
        lock.lock(); let wanted = wantUsers, activeUser = wantActiveUser, started = controllersChanged; lock.unlock()
        func stillOurs() -> Bool { lock.lock(); defer { lock.unlock() }; return controllersChanged == started }
        var ask = false
        /// The selected controller's dialog. False: it may still be open. A pick that changed whose controller it is
        /// is saved by whoever ends the restore, not here: saving stops a restore.
        func answer() -> Bool {
            assignQueue.sync {
                // Read here, after any wait of the previous link: one that lost its link asks again on this one.
                lock.lock()
                if uptimeSeconds() < askOnRestoreUntil { ask = true }
                askOnRestoreUntil = 0
                lock.unlock()
                guard ask else {
                    return config.autoAssign ? autoAssign(link) : true
                }
                let asked = askPerson(link, save: false)
                return asked == .answered || asked == .notShown
            }
        }
        guard link.hello.flags & PMCP.flagPads != 0, let pads else {
            if !wanted.isEmpty { notice = "This padd has one controller; Update padd for more." }
            _ = answer()
            return
        }
        do {
            let connected = pads.extraUsers
            let missing = wanted.filter { !connected.contains($0) }
            if missing.isEmpty {
                if connected != wanted { saveControllers() }  // padd knows better: it kept running
                else {
                    let pad = activeUser.flatMap { pads.controller(forUser: $0) } ?? 1
                    if pads.active != pad { _ = try selectPad(pad, link: link, save: false) }
                }
                _ = answer()
                // A pick can take another controller's user: what padd says now is the choice to keep.
                lock.lock(); let saved = wantUsers; lock.unlock()
                if let users = self.pads?.extraUsers, users != saved { saveControllers() }
                return
            }
            if pads.active != 1 { _ = try selectPad(1, link: link, save: false) }
            guard answer() else { return }
            // Users who are still signed in first: for one who is not, "connect" takes the next free user, who must
            // not be someone else on this list.
            let signedIn = Set(loginUsers?.users.map(\.id) ?? [])
            var complete = true
            for user in missing.filter({ signedIn.contains($0) }) + missing.filter({ !signedIn.contains($0) }) {
                guard stillOurs() else { return }
                // Picked for an earlier controller by the person: padd would answer "already connected".
                if self.pads?.controller(forUser: user) != nil { continue }
                let before = Set(self.pads?.connected ?? [])
                let status = try link.padsCommand(.pad, signedIn.contains(user) ? "connect \(user)" : "connect",
                                                  timeout: Hub.commandTimeout)
                refreshLoginUsers(link)
                guard status == 0, let pad = self.pads?.connected.first(where: { !before.contains($0) }) else {
                    notice = "Controllers: \(PMCP.padsText(.pad, status == 0 ? 28 : status))."
                    statusChanged()
                    complete = false
                    continue
                }
                _ = try selectPad(pad, link: link, save: false)
                guard answer() else { return }
            }
            guard stillOurs() else { return }
            let pad = activeUser.flatMap { self.pads?.controller(forUser: $0) } ?? 1
            if self.pads?.active != pad { _ = try selectPad(pad, link: link, save: false) }
            if complete { saveControllers() }
        } catch {
            say("controllers: \(error)")
        }
    }

    // MARK: Remote Play input
    //
    // The on-screen keyboard exists only on the Remote Play controller, and `rp_button` is kept for older MCP servers
    // (the PS button itself is an ordinary padd button now); every other input stays on
    // padd. Same rules as padd input (the API checks the lease first): a held key wins, and nothing is sent unless
    // Remote Play is delivering fresh video. A held PS button is released when that hold is cancelled.

    private func remotePlay() throws -> RemotePlaySource {
        guard let remote = source as? RemotePlaySource else {
            throw ApiError(code: "not_remote_play", message: "The PS button and keyboard need Remote Play as the "
                           + "video source (Settings ⌘, → Video source).")
        }
        return remote
    }

    private func setRemoteButtonsHeld(_ held: Bool) { lock.lock(); remoteButtonsHeld = held; lock.unlock() }

    /// Off the caller's thread: releasing waits on Remote Play's control queue, which may be joining a teardown.
    private func cancelRemoteButtons() {
        lock.lock(); let held = remoteButtonsHeld; let remote = currentSource as? RemotePlaySource; lock.unlock()
        guard held, let remote else { return }
        DispatchQueue.global().async { remote.releaseButtons() }
    }

    /// Holds the PS button for `holdMS`, then releases it and leaves the release gap.
    func pressPSButton(holdMS: Int, epoch: UInt64) throws {
        remoteInput.lock(); defer { remoteInput.unlock() }
        try controller.authorizeAgentInput(epoch: epoch, human: false)
        let remote = try remotePlay()
        setRemoteButtonsHeld(true)
        defer { remote.releaseButtons(); setRemoteButtonsHeld(false) }
        try remote.setButtons(UInt32(RP_BUTTON_PS))
        Thread.sleep(forTimeInterval: Double(holdMS) / 1000)
        remote.releaseButtons()
        Thread.sleep(forTimeInterval: releaseGapSeconds)
        try controller.checkInputEpoch(epoch)
    }

    /// Replaces the text of the open PS5 text field; with `submit`, closes the keyboard once the console echoed it.
    func setRemoteText(_ text: String, submit: Bool, timeout: Double, epoch: UInt64,
                       human: Bool = false) throws -> (RemotePlayKeyboardResult, Bool) {
        remoteInput.lock(); defer { remoteInput.unlock() }
        try controller.authorizeAgentInput(epoch: epoch, human: human)
        let remote = try remotePlay()
        let result = try remote.setKeyboardText(text, timeout: timeout)
        guard submit && result == .confirmed else { return (result, false) }
        try controller.authorizeAgentInput(epoch: epoch, human: human)
        try remote.closeKeyboard(accept: true)
        return (result, true)
    }

    /// accept keeps the text and closes the keyboard; otherwise the PS5 shows its own keyboard again (padd, DualSense).
    func closeRemoteKeyboard(accept: Bool, epoch: UInt64, human: Bool = false) throws {
        remoteInput.lock(); defer { remoteInput.unlock() }
        try controller.authorizeAgentInput(epoch: epoch, human: human)
        try remotePlay().closeKeyboard(accept: accept)
    }

    /// Keys mapped to commands (H = home).
    func keyCommand(_ name: String) {
        guard name == "home" else { return }
        DispatchQueue.global().async {
            _ = try? self.consoleCommand("home", "")
        }
    }

    // MARK: auto-assign

    /// Answers the selected controller's dialog: moves until its user's name is on the focused profile, scrolling when
    /// the row is longer than the panel, and presses Cross only then. When the name cannot be found, controller 1 answers
    /// the profile focused at first and the others press Cross nowhere. Stops if another controller is selected meanwhile.
    /// `expected`: the controller this was started for. Once another one is selected its keys would go elsewhere.
    /// False: the dialog may still be open (handed to the person, who left it).
    @discardableResult
    private func autoAssign(_ link: PadLink, pad expected: Int? = nil) -> Bool {
        guard let assigner else { return true }
        let layer = "auto-assign"
        let pad = pads?.active ?? 1
        if let expected, expected != pad {
            notice = "Controller \(expected) may still ask \"Who's using this controller?\": select it and answer with it."
            return false
        }
        let target = link.hello.userName
        var handed: String?  // what the person was asked, when the app could not answer
        func press(_ name: String) throws {
            // A watch outlives its link by seconds, and what it presses goes to the link of the moment.
            guard !link.closed else { throw BadInput("the padd link changed") }
            guard (pads?.active ?? 1) == pad else { throw BadInput("controller \(pad) is no longer selected") }
            var state = PadState()
            state.buttons = button(name)
            try? controller.set(client: layer, state)
            Thread.sleep(forTimeInterval: 0.1)
            controller.release(client: layer)
            Thread.sleep(forTimeInterval: 0.3)
        }
        let answered = assigner.assignIfAsked(frame: { sink.latestBuffer() }, answer: { buffer in
            keepFrame("auto-assign-before.jpg")
            lock.lock(); var others = Array(knownUsersNow.values); lock.unlock()
            others += (loginUsers?.users ?? []).map(\.name)
            others.removeAll { $0.caseInsensitiveCompare(target ?? "") == .orderedSame }
            func isTarget(_ name: String?, tolerant: Bool) -> Bool {
                guard let name, let target else { return false }
                return Assigner.userIndex([name], target: target, tolerant: tolerant, others: others) != nil
            }
            func dialogOpen() -> CVPixelBuffer? {
                guard let latest = sink.latestBuffer(), assigner.score(latest) >= Assigner.minScore else { return nil }
                return latest
            }
            var net = 0  // Rights minus Lefts so far
            func move(_ direction: String) throws {
                try press(direction)
                net += direction == "right" ? 1 : -1
                Thread.sleep(forTimeInterval: 0.4)  // the row scrolls
            }
            do {
                var confirmed = false, heading = "right", absentReads = 0
                search: for _ in 0..<12 where target != nil {
                    guard let frame = dialogOpen() else {
                        say("auto-assign: the dialog closed; not pressing")
                        return false
                    }
                    var seen = assigner.profiles(frame)
                    if isTarget(Assigner.focused(seen), tolerant: true) {
                        // One video frame can misread a letter that the next one gets right.
                        for _ in 0..<3 where !isTarget(Assigner.focused(seen), tolerant: false) {
                            Thread.sleep(forTimeInterval: 0.4)
                            seen = sink.latestBuffer().map(assigner.profiles) ?? seen
                        }
                        confirmed = isTarget(Assigner.focused(seen), tolerant: true)
                        if confirmed { break search }
                    }
                    if let wanted = seen.first(where: { isTarget($0.name, tolerant: true) }) {
                        try move(wanted.x > 0.5 ? "right" : "left")
                    } else if seen.contains(where: { $0.x > 0.9 }), heading == "right" {
                        try move("right")
                    } else if seen.contains(where: { $0.x < 0.1 }) {
                        heading = "left"
                        try move("left")
                    } else {
                        absentReads += 1
                        if absentReads > 3 { break search }
                        Thread.sleep(forTimeInterval: 0.4)
                    }
                }
                if confirmed {
                    say("auto-assign: focus is on \(target ?? "?")")
                } else if pad == 1 {
                    // The name could not be found: the profile focused at first, which only controller 1 may take on trust.
                    say("auto-assign: \(target ?? "the pad's user") not found; answering the first focused profile")
                    while net != 0 { try move(net > 0 ? "left" : "right") }
                } else {
                    say("auto-assign: \(target ?? "the pad's user") not found; not pressing")
                    handed = pickNotice(pad, user: target)
                    notice = handed
                    return false
                }
                // Reading the names takes time: someone may have answered, and a press would land on the next screen.
                guard dialogOpen() != nil else {
                    say("auto-assign: the dialog closed; not pressing")
                    return false
                }
                say("auto-assign: pressing Cross")
                try press("cross")
            } catch {
                say("auto-assign: \(error); not answering")
                return false
            }
            return true
        }, log: { say($0) })
        if answered {
            keepFrame("auto-assign-after.jpg")
            notice = pad != 1
                ? "Answered \"Who's using this controller?\" with \(target ?? "its user") for controller \(pad)."
                : "Answered \"Who's using this controller?\" with controller 1. If your DualSense turned off, "
                    + "press its PS button and pick the same user; both controllers then work."
        } else if let handed {
            // The person answers it: wait for that, and learn who they pick. A restore saves at its end.
            let asked = askPerson(link, pad: pad, announced: handed, save: expected != nil)
            return asked == .answered || asked == .notShown
        }
        return true
    }

    private enum Asked { case answered, notShown, open, linkLost }

    /// Whether the dialog is on screen; nil without a fresh frame, which proves nothing either way.
    private func dialogShowing() -> Bool? {
        let sink = self.sink
        guard let assigner, sink.frameAge >= 0, sink.frameAge < 2, let frame = sink.latestBuffer() else { return nil }
        return assigner.score(frame) >= Assigner.minScore
    }

    /// The person answers the selected controller's dialog with the keyboard. The window asks for it (`announced`: it
    /// already does; else once the dialog shows), and this waits until the dialog is seen gone, `patience` s at most.
    /// `.open`: it may still be there, also when no video shows whether it is. `.linkLost`: the next link's restore
    /// asks again, since it would otherwise answer by itself. `expected`: as for `autoAssign`.
    /// While it waits it reads which profile is picked, and padd's record follows (`recordPick`); `save` keeps that as
    /// the person's choice.
    private func askPerson(_ link: PadLink, pad expected: Int? = nil, announced: String? = nil, save: Bool,
                           patience: Double = 120) -> Asked {
        let pad = pads?.active ?? 1
        lock.lock(); askingPadNow = expected ?? pad; lock.unlock()
        defer {
            lock.lock(); askingPadNow = nil; lock.unlock()
            statusChanged()
        }
        if let expected, expected != pad {
            notice = "Controller \(expected) may still ask \"Who's using this controller?\": select it and answer with it."
            return .notShown
        }
        func lost() -> Asked {
            say("controller \(pad): the padd link dropped with its dialog unanswered; the next link asks again")
            askOnNextRestore()
            return .linkLost
        }
        askCond.lock(); askInputs = []; askCond.unlock()
        defer { askCond.lock(); askInputs = nil; askCond.unlock() }
        var asked = announced, sawFrame = false
        var deadline = uptimeSeconds() + 6  // as auto-assign: the dialog can reach the video after the connect
        while true {
            if link.closed { return lost() }
            let showing = dialogShowing()
            if showing == true { break }
            sawFrame = sawFrame || showing != nil
            if uptimeSeconds() >= deadline { return sawFrame ? .notShown : .open }
            Thread.sleep(forTimeInterval: 0.5)
        }
        if asked == nil {
            // Controller 1 is the one a person gives to somebody else: no name there.
            asked = pickNotice(pad, user: pad == 1 ? nil : controllerName(pad))
            notice = asked
        }
        deadline = uptimeSeconds() + patience
        var watch = PickWatch()
        var goneAt = 0.0, lastInput = 0.0, lastRead = 0.0
        var lastFrame: UInt64?
        while true {
            if link.closed { return lost() }
            let at = uptimeSeconds(), sink = self.sink, age = sink.frameAge
            if let assigner, age >= 0, age < 2, let frame = sink.latestBuffer() {
                if assigner.score(frame) < Assigner.minScore {
                    goneAt = at
                    break
                }
                // Reading the names costs more than looking for the title: now and then, and at once after a key. Only
                // once frames have arrived since the last reading, timed by the capture: video that stopped says nothing
                // about what was picked since.
                let count = sink.frames
                if count != lastFrame, age < 0.3, at - lastInput < 1.5 || at - lastRead >= 0.4 {
                    watch.read(Assigner.focusedProfile(assigner.profiles(frame)), at: at - age)
                    lastRead = at
                    lastFrame = count
                }
            }
            if at >= deadline { return .open }
            for input in takeAskInputs(wait: at - lastInput < 1.5 ? 0.02 : 0.2) {
                watch.sent(input.state, at: input.at)
                lastInput = input.at
            }
        }
        // What was sent before the dialog was seen gone; a key after that is for the next screen.
        for input in takeAskInputs(wait: 0) where input.at <= goneAt { watch.sent(input.state, at: input.at) }
        lock.lock(); let unchanged = noticeText == asked; if unchanged { noticeText = nil }; lock.unlock()
        if unchanged { statusChanged() }
        refreshLoginUsers(link)
        if (pads?.active ?? 1) == pad, let name = watch.picked(goneAt: goneAt), recordPick(link, pad: pad, name: name), save {
            saveControllers()
        }
        return .answered
    }

    /// The saved choice follows a recorded pick at once, also when a restore stops before it saves: the controller
    /// added for `from` is `to`'s now, and `to` has no other.
    private func rememberPick(pad: Int, from: Int32, to: Int32) {
        lock.lock()
        var users = wantUsers
        if pad == 1 {
            users.removeAll { $0 == to }
        } else if let index = users.firstIndex(of: from) {
            users[index] = to
            users = users.enumerated().filter { $0.element != to || $0.offset == index }.map(\.element)
        }
        let changed = users != wantUsers || wantActiveUser == from
        wantUsers = users
        if wantActiveUser == from { wantActiveUser = pad == 1 ? nil : to }
        var saved: [String: Any] = ["users": users.map { Int($0) }]
        if let active = wantActiveUser { saved["active_user"] = Int(active) }
        lock.unlock()
        if changed, let data = try? JSONSerialization.data(withJSONObject: saved, options: .sortedKeys) {
            try? data.write(to: URL(fileURLWithPath: stateDir + "/controllers"), options: .atomic)
        }
    }

    /// With the controller's lock held: only notes it.
    private func noteAskInput(_ state: PadState, at: Double) {
        askCond.lock()
        if askInputs != nil {
            askInputs?.append((at, state))
            askCond.signal()
        }
        askCond.unlock()
    }

    /// What the pad was sent since the last call, waiting up to `wait` s for something.
    private func takeAskInputs(wait: Double) -> [(at: Double, state: PadState)] {
        askCond.lock(); defer { askCond.unlock() }
        if askInputs?.isEmpty == true, wait > 0 { _ = askCond.wait(until: Date().addingTimeInterval(wait)) }
        let inputs = askInputs ?? []
        askInputs?.removeAll()
        return inputs
    }

    /// The person gave controller `pad` to the profile read as `name`. When that is not the user padd has for it,
    /// padd's record follows (padd 1.10), and a controller that had this user is left with none: the console moved
    /// them ("Switch Controller"). Only when the name is one signed-in user's and nobody else's, since the pick signs
    /// that user in and a wrong name is worse than an old one. True: the record changed.
    private func recordPick(_ link: PadLink, pad: Int, name: String) -> Bool {
        func named(_ other: String) -> Bool { other.caseInsensitiveCompare(name) == .orderedSame }
        // A signed-out profile of the same name may be the one picked, before its sign-in reaches the list.
        lock.lock(); let known = knownUsersNow.filter { named($0.value) }.map(\.key); lock.unlock()
        var user: Int32?
        for attempt in 0..<6 {  // a sign-in takes a moment to reach the list
            if attempt > 0 {
                Thread.sleep(forTimeInterval: 0.5)
                refreshLoginUsers(link)
            }
            let same = (loginUsers?.users ?? []).filter { named($0.name) }.map(\.id)
            if Set(same + known).count > 1 {
                say("controller \(pad): several profiles are named \(name); not recording the pick")
                return false
            }
            user = same.first
            if user != nil { break }
        }
        guard let user, let pads, pads.connected.contains(pad), pads.userIDs[pad - 1] != user else { return false }
        guard link.hello.flags & PMCP.flagPadUsers != 0 else {
            notice = "Controller \(pad) went to \(name), but this padd cannot record that and still shows "
                + "\(controllerName(pad) ?? "its first user"): Update padd."
            return false
        }
        do {
            let loser = pads.controller(forUser: user)
            guard try link.padsCommand(.pad, "user \(pad) \(user)", timeout: Hub.commandTimeout) == 0 else { return false }
            if let loser { _ = try link.padsCommand(.pad, "user \(loser) 0", timeout: Hub.commandTimeout) }
            refreshLoginUsers(link)
            rememberPick(pad: pad, from: pads.userIDs[pad - 1], to: user)
            notice = loser.map { "\(name) moved to controller \(pad). Controller \($0) has no user now." }
                ?? "Controller \(pad) is \(name)'s."
            return true
        } catch {
            say("controller \(pad): \(error); the pick was not recorded")
            return false
        }
    }

    /// Evidence of an automatic press: a copy of the current frame in the state dir.
    private func keepFrame(_ name: String) {
        sink.writeNow()
        let dest = stateDir + "/" + name
        try? FileManager.default.removeItem(atPath: dest)
        try? FileManager.default.copyItem(atPath: stateDir + "/latest.jpg", toPath: dest)
    }

    // MARK: lifecycle

    /// Release input and drop the padd link (padd's disconnect rule goes neutral too). padd keeps running.
    func quit() {
        ui?.willQuit()
        controller.close()
        source?.stop()
        var info = stat()
        if let bound = boundSocket, lstat(socketPath, &info) == 0, info.st_ino == bound { unlink(socketPath) }
        exit(0)
    }
}
