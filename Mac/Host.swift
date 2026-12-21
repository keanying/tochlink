import AppKit
#if canImport(SharkPeer)
import SharkPeer
#endif
import ApplicationServices
import OSLog

extension PrivacyExitKey {
    // ANSI virtual keys also work while a non-Latin input method is selected.
    private static let letters: [UInt16: Character] = [
        0:"A", 11:"B", 8:"C", 2:"D", 14:"E", 3:"F", 5:"G", 4:"H", 34:"I",
        38:"J", 40:"K", 37:"L", 46:"M", 45:"N", 31:"O", 35:"P", 12:"Q",
        15:"R", 1:"S", 17:"T", 32:"U", 9:"V", 13:"W", 7:"X", 16:"Y", 6:"Z"
    ]

    static func matches(_ key: String, code: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        if key == "Esc" { return code == 53 }
        let held = modifiers.intersection([.shift, .control, .option, .command])
        if key == "Shift+Esc" { return code == 53 && held == .shift }
        guard held == [.control, .shift], let letter = letters[code] else { return false }
        return key == "Ctrl+Shift+\(letter)"
    }
}

enum HostAccess {
    static var granted: Bool { CGPreflightScreenCaptureAccess() && AXIsProcessTrusted() }
    static let explanation = "请先允许屏幕录制和辅助功能。"
}


@MainActor
final class Host: ObservableObject {
    @Published var online = false
    @Published var account: CloudAccount?
    @Published var cloudNote = ""
    private var cloudWorker: Task<Void, Never>?
    private struct Enrollment: Codable {
        let owner: String
        let pairing: Pairing
        var credential: CloudAccount?
    }
    private let deviceKey: String
    private let legacyKey: String
    private var enrollmentKey: String {
        UserDefaults.standard.string(forKey: deviceKey + ".activeItem") ?? deviceKey
    }
    static func storedAccount(deviceKey: String = "device", legacyKey: String = CloudAccount.storage) -> CloudAccount? {
        guard !UserDefaults.standard.bool(forKey: deviceKey + ".revoked") else { return nil }
        if let active = UserDefaults.standard.string(forKey: deviceKey + ".activeItem") {
            return SecureStore.read(Enrollment.self, active)?.credential
        }
        return SecureStore.read(Enrollment.self, deviceKey)?.credential ?? SecureStore.read(CloudAccount.self, legacyKey)
    }
    @Published var invitation: Pairing?
    @Published var bindingNote = ""
    @Published var binding = false
    private var binder: Task<Void, Never>?
    func cancelInvite() { binder?.cancel(); binder = nil; invitation = nil; binding = false; bindingNote = "" }
    @Published private(set) var credentialExpired = false
    func checkBindingForCode() async throws -> Pairing? {
        guard let current=account else{return nil}
        guard let pair=savedPairing,let device=pair.device else{throw LinkError("无法生成绑定码。")}
        let raw:Data
        do { raw=try await current.post("commerce/binding-state",data:JSONEncoder().encode(["device":device.uuidString.lowercased()])) }
        catch is InvalidHostCredential {
            try Task.checkCancellation()
            guard current.token==account?.token,!unlinking else {throw CancellationError()}
            forgetLocalBinding(expired:true)
            return nil
        }
        try Task.checkCancellation()
        guard current.token==account?.token,!unlinking else{throw CancellationError()}
        let status=try JSONDecoder().decode([String:String].self,from:raw)["state"]
        if status=="active"{return pair}
        guard status=="revoked" else{throw LinkError("绑定回执无效。")}
        forgetLocalBinding()
        return nil
    }
    func invite() {
        guard !unlinking else { return }
        cancelInvite()
        guard authorized() else { bindingNote = HostAccess.explanation; return }
        binding = true
        binder = Task {
            let service = CloudAccount(host: account?.serviceHost ?? CloudAccount.service, port: account?.port ?? 443, username: "", token: "")
            do {
                while !Task.isCancelled {
                    guard authorized() else { throw LinkError(HostAccess.explanation) }
                    var pair = Pairing(host: service.host, port: service.port, secret: Pairing.newKey())
                    let id = UUID()
                    pair.device = id
                    let device = id.uuidString.lowercased()
                    let raw = try await service.post("enroll/start", data: JSONEncoder().encode(["device":device]))
                    let tokens = try JSONDecoder().decode([String:String].self, from: raw)
                    guard let claim = tokens["claim"], let poll = tokens["poll"] else { throw LinkError("无法生成绑定码。") }
                    try Task.checkCancellation()
                    pair.claim = claim
                    invitation = pair
                    for _ in 0..<130 {
                        try await Task.sleep(for: .seconds(2))
                        guard authorized() else { throw LinkError(HostAccess.explanation) }
                        let raw = try await service.post("enroll/poll", data: JSONEncoder().encode(["device":device,"secret":poll]))
                        guard !raw.isEmpty else { continue }
                        let login = try JSONDecoder().decode([String:String].self, from: raw)
                        guard let user = login["username"], let token = login["token"] else { throw LinkError("绑定回执无效。") }
                        try Task.checkCancellation()
                        pair.claim = nil
                        guard authorized() else { throw LinkError(HostAccess.explanation) }
                        let linked = CloudAccount(host: service.host, port: service.port, username: user, token: token)
                        // An old development build may own a retired keychain item.
                        // A fresh pairing must never need write access to that item.
                        let newKey = deviceKey + "." + device
                        try SecureStore.save(Enrollment(owner: user, pairing: pair, credential: linked), newKey)
                        if newKey != deviceKey { UserDefaults.standard.set(newKey, forKey: deviceKey + ".activeItem") }
                        UserDefaults.standard.removeObject(forKey: deviceKey + ".revoked")
                        stop()
                        cachedPair = pair
                        credentialExpired=false; account = linked; invitation = nil; binding = false; bindingNote = ""
                        allow(true)
                        return
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                binding = false; invitation = nil; bindingNote = error.localizedDescription
            }
        }
    }
    static var currentComputer: String { ProcessInfo.processInfo.hostName }
    private var cachedPair: Pairing?
    var savedPairing: Pairing? {
        guard let account else{return nil}
        if let cachedPair{return cachedPair}
        guard let entry=SecureStore.read(Enrollment.self,enrollmentKey), entry.owner==account.username else{return nil}
        cachedPair=entry.pairing;return cachedPair
    }
    // Only a settings change writes a preference. Session teardown never changes it.
    private func sharingPreference(_ name: String, defaultValue: Bool = true) -> Bool {
        let key = deviceKey + "." + name
        guard let stored = UserDefaults.standard.object(forKey: key) else { return defaultValue }
        return stored as? Bool ?? false
    }
    @Published private(set) var initialMapping = false
    func allowInitialMapping(_ enabled: Bool) {
        guard account != nil, online, temporaryMapping else { return }
        UserDefaults.standard.set(enabled, forKey: deviceKey + ".initialMapping")
        applyTemporaryMapping(true)
    }
    @Published private(set) var temporaryMapping = false
    func allowTemporaryMapping(_ enabled: Bool) {
        guard account != nil, online else { return }
        UserDefaults.standard.set(enabled, forKey: deviceKey + ".temporaryMapping")
        applyTemporaryMapping(enabled)
    }
    private func applyTemporaryMapping(_ enabled: Bool) {
        temporaryMapping = enabled
        initialMapping = enabled && sharingPreference("initialMapping", defaultValue: true)
        #if canImport(SharkPeer)
        PeerSetMappingAllowed(temporaryMapping)
        PeerSetInitialMappingAllowed(initialMapping)
        #endif
    }
    func allow(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: "remoteAllowed")
        if enabled { start() } else { stop() }
    }
    @Published private(set) var unlinking = false

    func unlinkAccount() async throws {
        guard let account, !unlinking else { return }
        unlinking = true
        defer { unlinking = false }
        cancelInvite()
        allow(false)
        guard let device = savedPairing?.device else { forgetLocalBinding(expired:true); return }
        do { _ = try await account.post("commerce/unlink", data: JSONEncoder().encode(["Device":device.uuidString])) }
        catch is InvalidHostCredential { forgetLocalBinding(expired:true); return }
        forgetLocalBinding()
    }

    private func forgetLocalBinding(expired:Bool=false) {
        SkyConsent.shared.revoke()
        credentialExpired=expired
        cancelInvite()
        allow(false)
        UserDefaults.standard.set(true, forKey: deviceKey + ".revoked")
        cachedPair=nil
        self.account = nil
        cleanRevokedCredentials()
    }

    func cleanRevokedCredentials() {
        guard account == nil, UserDefaults.standard.bool(forKey: deviceKey + ".revoked") else { return }
        do {
            try SecureStore.remove(enrollmentKey)
            try SecureStore.remove(legacyKey)
            UserDefaults.standard.removeObject(forKey: deviceKey + ".revoked")
            note = ""
        } catch {
            Logger(subsystem:"org.example.community.host", category:"Binding").error("Revoked credential cleanup: \(error.localizedDescription, privacy:.public)")
        }
    }
    private func startCloud() {
        guard let account else { return }
        cloudWorker?.cancel()
        do {
            let paired: Pairing
            if let saved = savedPairing, saved.serviceHost == account.serviceHost, saved.port == account.port { paired = saved }
            else {
                var newPair = Pairing(host: account.serviceHost, port: account.port, secret: Pairing.newKey())
                newPair.device = UUID()
                try SecureStore.save(Enrollment(owner: account.username, pairing: newPair), enrollmentKey)
                cachedPair = newPair
                paired = newPair
            }
            guard let device = paired.device else { return }
            monitorEvents(account,device)
            let epoch = generation
            cloudNote = "正在连接"
            cloudWorker = Task {
                await CloudDevice.serve(pairing: paired, device: device, account: account, releaseInput: {
                    guard self.generation == epoch,let desktop=self.desktop as? MacDesktop else{return}
                    desktop.releaseCommand();desktop.releaseDrag()
                }, pauseVideo: {
                    guard self.generation == epoch else { return }
                    self.desktop.stopReading()
                    self.frames.removeAll()
                    self.focus=nil
                    self.videoSelection=nil
                }, prepareDisplays: {
                    guard self.generation == epoch, self.online, self.authorized() else { return }
                    (self.desktop as? MacDesktop)?.prepareDisplays()
                }, expired: {
                    guard self.generation == epoch, self.account?.token == account.token else { return }
                    self.forgetLocalBinding(expired:true)
                }) { request in
                    guard self.generation == epoch else { return .rejected("共享已结束。") }
                    return await self.handle(request)
                } status: { message in
                    if self.generation == epoch { self.cloudNote = message }
                }
            }
        } catch { cloudNote = error.localizedDescription }
    }
    @Published var note = ""
    @Published var hasViewer = false
    private let authorized: () -> Bool
    private let desktop: DesktopIO
    private var frames = [UUID: FrameContext]()
    private var receipts = [UUID: Reply]()
    private var receiptOrder = [UUID]()
    private var acting = false
    private var focus: (token: UUID, window: String)?
    private var videoSelection:UUID?
    private var capturing = false
    private var activeAction: Task<Void, Error>?
    init(desktop: DesktopIO? = nil, account: CloudAccount? = nil,
         deviceKey: String = "device", legacyKey: String = CloudAccount.storage,
         authorized: @escaping () -> Bool = { HostAccess.granted }) {
        self.authorized = authorized
        self.deviceKey = deviceKey
        privacyExitKey = PrivacyExitKey.normalized(UserDefaults.standard.string(forKey: deviceKey + ".privacyExitKey"))
        self.legacyKey = legacyKey
        self.account = account
        self.desktop = desktop ?? MacDesktop()
    }
    private var savingFiles = Set<UUID>()
    private var watchWorker:Task<Void,Never>?
    private func monitorEvents(_ account:CloudAccount,_ device:UUID){
        watchWorker?.cancel()
        watchWorker=Task {
            let folder=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Sharkode/task-events")
            var watched=[String:String](), states=[String:String](), pending=[String:[String:String]](), candidates=[String:String]()
            var inTurn=Set<String>()
            var refresh=Date.distantPast
            while !Task.isCancelled {
                if Date()>=refresh{
                    if let data=try? await account.post("watch/"+device.uuidString.lowercased()+"/windows",timeout:4), let list=try? JSONDecoder().decode([String:String].self,from:data){watched=list}
                    inTurn=inTurn.filter{watched[$0] != nil}
                    states=states.filter{watched[$0.key] != nil};pending=pending.filter{watched[$0.key] != nil};candidates=candidates.filter{watched[$0.key] != nil}
                    refresh=Date().addingTimeInterval(watched.isEmpty ? 4:6)
                }
                if let mac=desktop as? MacDesktop{
                    for (handle,id) in watched {
                        guard !Task.isCancelled else{return}
                        if pending[handle]==nil {
                            guard let observed=await mac.observeWatch(id,handle:handle) else{candidates[handle]=nil;continue}
                            if observed=="failed" { inTurn.remove(handle); states[handle]=observed; candidates[handle]=nil; continue }
                            let active = ["running","input_required","approval"].contains(observed)
                            if active { inTurn.insert(handle) }
                            guard active || candidates[handle]==observed else{candidates[handle]=observed;continue}
                            candidates[handle]=observed
                            let old=states.updateValue(observed,forKey:handle)
                            let kind = active && old != observed ? observed : (observed=="idle" && inTurn.remove(handle) != nil ? "turn_finished":nil)
                            if let kind {
                                pending[handle] = ["kind": kind, "id": UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                                                   "source": mac.watchSource(id, handle: handle) ?? ""]
                            }
                        }
                        if let payload=pending[handle],let data=try? JSONEncoder().encode(payload),
                           (try? await account.post("watch/"+device.uuidString.lowercased()+"/"+handle+"/event",data:data,timeout:4)) != nil || payload["kind"]=="running" {pending[handle]=nil}
                    }
                }
                let files=(try? FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:[.contentModificationDateKey])) ?? []
                for file in files.filter({$0.pathExtension=="json"}).sorted(by:{$0.lastPathComponent<$1.lastPathComponent}).prefix(12){
                    guard !Task.isCancelled else{return}
                    if let date=(try? file.resourceValues(forKeys:[.contentModificationDateKey]))?.contentModificationDate,Date().timeIntervalSince(date)>600{try? FileManager.default.removeItem(at:file);continue}
                    guard let d=try? Data(contentsOf:file),d.count<2048,let x=try? JSONDecoder().decode([String:String].self,from:d),let task=x["task"],task.range(of:"^[a-f0-9]{32}$",options:.regularExpression) != nil else{continue}
                    do{_=try await account.post("watch/"+device.uuidString.lowercased()+"/"+task+"/event",data:d);try FileManager.default.removeItem(at:file)}catch{break}
                }
                do{try await Task.sleep(for:.seconds(watched.isEmpty ? 3:1))}catch{return}
            }
        }
    }
    private var generation = UUID()
    func start() {
        guard authorized() else { note = HostAccess.explanation; return }
        guard !unlinking, !online, account != nil else { return }
        note = ""
        online = true
        #if SHARKODE_LID
        LidDesktop.sharing = true
        #endif
        privacyAllowed = sharingPreference("privacyAllowed")
        // Default to first-attempt mapping unless a local preference overrides it.
        applyTemporaryMapping(sharingPreference("temporaryMapping", defaultValue: true))
        // A previously remembered phone must never expand to all paired phones on upgrade.
        SkyReceiver.sharing = true
        applyMicrophone(sharingPreference("microphoneAllowed") && SkyConsent.shared.remembered == nil)
        startCloud()
    }
    @Published private(set) var microphoneAllowed = false
    func allowMicrophone(_ enabled: Bool) {
        guard !enabled || (account != nil && online && SkyConsent.shared.remembered == nil) else { return }
        UserDefaults.standard.set(enabled, forKey: deviceKey + ".microphoneAllowed")
        applyMicrophone(enabled)
    }
    private func applyMicrophone(_ enabled: Bool) {
        microphoneAllowed = enabled
        SkyReceiver.allowed = enabled
        if !enabled {
            SkyReceiver.current?.stop()
            #if PILOT_HOST
            RemotePilot.shared.close()
            #endif
        }
    }
    @Published private(set) var privacyAllowed = false
    private var curtain: [NSPanel] = []
    @Published private(set) var curtainLease: UUID?
    @Published private(set) var privacyExitKey: String
    private var emergencyExit: Task<Void, Never>?

    func setPrivacyExitKey(_ key: String) {
        guard curtainLease == nil, PrivacyExitKey.choices.contains(key) else { return }
        privacyExitKey = key
        UserDefaults.standard.set(key, forKey: deviceKey + ".privacyExitKey")
    }
    private var curtainTimeout: Task<Void, Never>?
    private var exitMonitors: [Any] = []
    private var configurationObserver: NSObjectProtocol?

    func allowPrivacy(_ value: Bool) {
        guard account != nil else { return }
        UserDefaults.standard.set(value, forKey: deviceKey + ".privacyAllowed")
        if value { privacyAllowed = true } else { revokePrivacyForSession() }
    }

    private func revokePrivacyForSession() {
        privacyAllowed = false
        closeCurtain()
    }

    private func closeCurtain() {
        curtainTimeout?.cancel()
        curtainTimeout = nil
        emergencyExit?.cancel()
        emergencyExit = nil
        curtainLease = nil
        exitMonitors.forEach { NSEvent.removeMonitor($0) }
        exitMonitors.removeAll()
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        for panel in curtain { panel.orderOut(nil) }
        curtain.removeAll()
        (desktop as? MacDesktop)?.setCurtainWindows([])
    }

    private static let sharingGlyph = NSImage(size: NSSize(width: 26, height: 20), flipped: false) { _ in
        NSColor.systemGreen.setStroke()
        let path = NSBezierPath(roundedRect: NSRect(x: 1, y: 4, width: 24, height: 15), xRadius: 2, yRadius: 2)
        path.lineWidth = 2
        path.move(to: .init(x: 7, y: 1))
        path.line(to: .init(x: 19, y: 1))
        path.move(to: .init(x: 13, y: 7))
        path.line(to: .init(x: 13, y: 15))
        path.move(to: .init(x: 9, y: 11))
        path.line(to: .init(x: 13, y: 15))
        path.line(to: .init(x: 17, y: 11))
        path.stroke()
        return true
    }

    private func privacy(_ lease: UUID, _ mode: String) -> Reply {
        guard privacyAllowed, let mac = desktop as? MacDesktop else { return .rejected("请在电脑端 Sharkode 设置中打开「允许手机开启隐私屏」。") }
        switch mode {
        case "off":
            closeCurtain()
            return privacyState()
        case "on":
            guard curtainLease == nil, !NSScreen.screens.isEmpty else { return .rejected("无法开启隐私屏，请刷新列表。") }
            for screen in NSScreen.screens {
                let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                panel.hidesOnDeactivate = false
                panel.ignoresMouseEvents = true
                panel.hasShadow = false
                panel.backgroundColor = .black
                panel.level = .screenSaver
                panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
                panel.setFrame(screen.frame, display: true)
                let center = CGPoint(x: screen.frame.width / 2, y: screen.frame.height / 2)
                guard let brand = NSImage(named: "SharkodeWordmark")?.copy() as? NSImage else {
                    closeCurtain()
                    return .rejected("无法显示隐私屏标识。")
                }
                brand.isTemplate = true
                let label = NSImageView(image: brand)
                label.contentTintColor = .white
                label.frame = CGRect(x: center.x - 75, y: center.y - 15, width: 150, height: 30)
                label.setAccessibilityLabel("Sharkode")
                panel.contentView?.addSubview(label)
                let status = NSImageView(frame: CGRect(x: center.x - 13, y: center.y - 53, width: 26, height: 24))
                status.image = Self.sharingGlyph
                status.setAccessibilityLabel("屏幕共享中，按 \(privacyExitKey) 退出隐私屏")
                panel.contentView?.addSubview(status)
                panel.orderFrontRegardless()
                curtain.append(panel)
                guard panel.isVisible, panel.windowNumber > 0 else {
                    closeCurtain()
                    return .rejected("无法在所有显示器上开启隐私屏。")
                }
            }
            mac.setCurtainWindows(Set(curtain.map { CGWindowID($0.windowNumber) }))
            curtainLease = lease
            let check: (NSEvent) -> Void = { [weak self] event in
                guard let self, self.curtainLease == lease, !event.isARepeat,
                      PrivacyExitKey.matches(self.privacyExitKey, code: event.keyCode, modifiers: event.modifierFlags) else { return }
                self.revokePrivacyForSession()
            }
            guard let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: check) else {
                revokePrivacyForSession()
                return .rejected("无法监听退出键，请检查电脑的辅助功能权限。")
            }
            exitMonitors.append(global)
            if let token = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { check($0); return $0 }) { exitMonitors.append(token) }
            // Keep a recovery path independent of keyboard repeat and the selected shortcut.
            emergencyExit = Task { [weak self] in
                var downAt: TimeInterval?
                while !Task.isCancelled, self?.curtainLease == lease {
                    if CGEventSource.keyState(.combinedSessionState, key: 53) {
                        let now = ProcessInfo.processInfo.systemUptime
                        if downAt == nil { downAt = now }
                        if self?.privacyExitKey == "Esc" || now - (downAt ?? now) >= 2 {
                            self?.revokePrivacyForSession()
                            return
                        }
                    } else { downAt = nil }
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                }
            }
            configurationObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.revokePrivacyForSession() }
            }
        case "renew":
            guard curtainLease == lease else { return .rejected("隐私屏已退出。") }
        default: return .rejected("无效操作。")
        }
        curtainTimeout?.cancel()
        curtainTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(9)) } catch { return }
            self?.closeCurtain()
        }
        return privacyState()
    }

    private func privacyState(windows: [WindowTarget]? = nil) -> Reply {
        guard case .state(var result) = state() else { return .rejected("共享已结束。") }
        result.windows = windows
        result.privacyAllowed = privacyAllowed
        result.privacyActive = curtainLease != nil
        result.privacyExitKey = privacyExitKey
        return .state(result)
    }

    func stop() {
        #if SHARKODE_LID
        LidDesktop.sharing = false
        #endif
        applyTemporaryMapping(false)
        SkyReceiver.sharing = false
        applyMicrophone(false)
        revokePrivacyForSession()
        watchWorker?.cancel();watchWorker=nil
        cloudWorker?.cancel(); cloudWorker = nil; cloudNote = ""
        (desktop as? MacDesktop)?.cancelChatFocus()
        (desktop as? MacDesktop)?.releaseCommand()
        desktop.stopReading()
        activeAction?.cancel()
        attachments.clear()
        generation = UUID()
        online = false
        hasViewer = false
        focus = nil
        frames.removeAll()
        receipts.removeAll()
        receiptOrder.removeAll()
        note = ""
    }
    private let displayWake = DisplayWakeOnView()
    private let attachments = AttachmentInbox()
    private func state(_ frame: DesktopFrame? = nil) -> Reply {
        .state(Snapshot(instance: generation, computer: ProcessInfo.processInfo.hostName, inputEnabled: desktop.inputEnabled, frame: frame, supportsLivePreview: true, displayVideo:true, mediaPush:true, switchesVideoWindow:true, supportsAttachments:true, hostPlatform:"macos", supportsPeer: true, trickleV1:true, desktopBuild:Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""), supportsVideo: true, supportsMotionFrames: true, supportsMacGestures:true, supportsPointerPad: true, supportsManualInput: true, supportsCommandHold:desktop is MacDesktop, supportsLiveDrag:true, supportsRelativePad:true, supportsFluidScroll: true, supportsClipboard: true))
    }
    // Plain text on the general pasteboard, for a paired controller's copy
    // and paste. Only reached after authorized() and while sharing is online.
    private func clipboard(_ operation: String, _ text: String?) -> Reply {
        let board = NSPasteboard.general
        switch (operation, text) {
        case ("read", nil):
            let value = board.string(forType: .string) ?? ""
            guard ClipboardText.valid(value) else { return .rejected("剪贴板内容过大或格式无效。") }
            guard case .state(var snap) = state() else { return .rejected("共享已结束。") }
            snap.clipboardText = value
            return .state(snap)
        case ("write", let text?):
            guard ClipboardText.valid(text) else { return .rejected("剪贴板内容过大或格式无效。") }
            board.clearContents()
            guard board.setString(text, forType: .string) else { return .rejected("无法写入剪贴板。") }
            return state()
        default:
            return .rejected("剪贴板请求无效。")
        }
    }
    func handle(_ request: Request) async -> Reply {
        guard authorized() else { if online { stop() }; return .rejected(HostAccess.explanation) }
        guard online else { return .rejected("共享已结束。") }
        if !hasViewer { hasViewer = true }
        let epoch = generation
        switch request {
        case .screen, .window, .revealWindow, .readingWindow, .videoWindow: displayWake.viewing()
        default: break
        }
        switch request {
        case .privacyScreen(let instance, let lease, let mode):
            guard instance == epoch else { return .rejected("共享已变更。") }
            if mode == "on" {
                guard let account else { return .rejected("请先登录。") }
                do { _ = try await account.post("commerce/privacy-access",timeout:3) }
                catch { return .rejected(error.localizedDescription) }
                guard generation == epoch, online else { return .rejected("共享已变更。") }
            }
            return privacy(lease, mode)
        case .attachment(let packet):
            guard packet.instance == epoch, desktop.inputEnabled else { return .rejected("电脑共享已变更。") }
            if savingFiles.contains(packet.id) { return .rejected("文件正在保存中。") }
            var debit: ((String) async throws -> Void)?
            if packet.operation == "finish", let account {
                guard let device = savedPairing?.device else {return .rejected("请重新连接电脑。")}
                if let key = attachments.pendingSave(packet) {
                    guard savingFiles.insert(packet.id).inserted else {return .rejected("文件正在保存中。")}
                    debit = { phase in
                        let body = try JSONEncoder().encode(["Device":device.uuidString,"Action":key,"Phase":phase])
                        _ = try await account.post("commerce/upload-meter",data:body,timeout:4)
                    }
                }
            }
            defer { if debit != nil {savingFiles.remove(packet.id)} }
            do {
                try await debit?("save")
                guard generation == epoch, online, desktop.inputEnabled else {throw LinkError("共享已变更。")}
                let result = try attachments.receive(packet, desktop: desktop)
                guard case .state(var snap) = state() else { return .rejected("共享已结束。") }
                snap.attachmentResult = result
                return .state(snap)
            } catch {
                if let debit, !(error is RemoteRejection) { Task { try? await debit("refund") } }
                return .rejected(error.localizedDescription)
            }
        case .status: return state()
        case .clipboard(let operation, let text):
            return clipboard(operation, text)
        case .detailedWindow,.peerOffer,.peerCandidates,.peerLease,.openPreview: return .rejected("请通过已配对的公网连接打开窗口。")
        case .windows:
            do {
                let choices = try await desktop.windows()
                guard epoch == generation, online else { return .rejected("共享已结束。") }
                return privacyState(windows: choices)
            } catch { return .rejected(error.localizedDescription) }
        case .revealWindow(let id):
            guard !acting else { return .rejected("正在操作窗口，请稍后重试。") }
            acting = true
            defer { acting = false }
            do { try await desktop.reveal(window:id); return state() }
            catch { return .rejected(error.localizedDescription) }
        case .readingWindow(let id, let after), .videoWindow(let id, let after):
            guard !capturing, after.isFinite, after >= 0 else { return .rejected("正在刷新画面。") }
            if PeerCapture.mediaTrack && videoSelection != PeerCapture.selection {
                frames.removeAll()
                focus=nil
                videoSelection=PeerCapture.selection
            }
            capturing = true
            defer { capturing = false }
            do {
                let video: Bool
                if case .videoWindow = request { video = true } else { video = false }
                let samples = try await desktop.readingFrames(window: id, after: after, video: video)
                guard epoch == generation, !PeerCapture.mediaTrack || videoSelection == PeerCapture.selection else { return .rejected("共享已结束。") }
                frames = frames.filter { ProcessInfo.processInfo.systemUptime - $0.value.captured < 6 }
                var pictures = samples.map { sample, context in
                    var frame=sample
                    // A rapid A → B → A can reuse the capture buffer, but an
                    // input token from the earlier selection must stay invalid.
                    if PeerCapture.selection != nil {frame.id=UUID()}
                    frames[frame.id] = context
                    return frame
                }
                if pictures.isEmpty, case .state(var result) = state() { result.unchanged = true; return .state(result) }
                guard let last = pictures.popLast(), case .state(var result) = state(last) else { throw LinkError("正在等待画面。") }
                result.motionFrames = pictures
                return .state(result)
            } catch { return .rejected(error.localizedDescription) }
        case .screen, .window:
            guard !capturing else { return .rejected("正在刷新画面。") }
            capturing = true
            defer { capturing = false }
            do {
                let result: (Data, FrameContext)
                if case .window(let id) = request, id != "$main-display" { result = try await desktop.capture(window: id) }
                else { result = try await desktop.capture() }
                let (jpeg, context) = result
                guard generation == epoch else { return .rejected("共享已结束。") }
                let id = UUID()
                frames = frames.filter { ProcessInfo.processInfo.systemUptime - $0.value.captured < 6 }
                frames[id] = context
                return state(DesktopFrame(id: id, jpeg: jpeg, target: context.target, sampledAt: context.captured))
            } catch { return .rejected(error.localizedDescription) }
        case .control(let action):
            guard action.instance == generation else { return .rejected("共享已变更，请重新配对。") }
            // A release must work even after the last video frame has expired.
            if let (phase,id)=action.gesture.commandHold,let mac=desktop as? MacDesktop {
                if phase == .up {mac.releaseCommand(id);return state()}
                if phase == .keep {
                    guard desktop.inputEnabled,mac.refreshCommand(id) else{return .rejected("⌘ 已松开，请重新按下。")}
                    return state()
                }
            }
            if let previous = receipts[action.id] { return previous }
            if acting, case .pointerMove = action.gesture { return state() }
            guard !acting, let frame = frames[action.frame], ProcessInfo.processInfo.systemUptime - frame.captured < 6 else { return .rejected("画面已过期或正在输入，请刷新后再试。") }
            if action.focus != nil, let id = frame.pinned, case .type = action.gesture,
               focus?.window != id || focus?.token != action.focus {
                return .rejected("请先在手机画面中点一下目标输入框。")
            }
            if action.gesture.isPrimaryClick { focus = nil }
            acting = true
            defer { acting = false; activeAction = nil }
            let task = Task {
                try Task.checkCancellation()
                if frame.pinned != nil, action.focus == nil, case .type = action.gesture { try await desktop.locateInput(on: frame) }
                try Task.checkCancellation()
                try await desktop.perform(action.gesture, on: frame)
            }
            activeAction = task
            let reply: Reply
            do {
                try await task.value
                if generation == epoch, action.gesture.isPrimaryClick, let id = frame.pinned { focus = (action.id, id) }
                if case .type = action.gesture, case .state(var result) = state() {
                    result.inputReadBack = (desktop as? MacDesktop)?.inputReadBack
                    reply = .state(result)
                } else { reply = state() }
            }
            catch { reply = .rejected(error.localizedDescription) }
            guard generation == epoch else { return .rejected("共享已结束。") }
            receipts[action.id] = reply
            receiptOrder.append(action.id)
            if receiptOrder.count > 512 { receipts.removeValue(forKey: receiptOrder.removeFirst()) }
            return reply
        }
    }
}

@MainActor
final class AttachmentInbox {
    private struct Entry {
        let packet: AttachmentPacket
        let folder: URL
        var completed: URL?
        var result: String?
        var touched = Date()
    }
    private var entries: [UUID: Entry] = [:]
    private let fm = FileManager.default
    private let downloads: URL
    init(downloads: URL = FileManager.default.urls(for:.downloadsDirectory,in:.userDomainMask)[0]) {
        self.downloads = downloads
    }

    private var reaper: Task<Void,Never>?
    private func scheduleCleanup() {
        guard reaper == nil else {return}
        reaper = Task { [weak self] in
            while !Task.isCancelled {
                do {try await Task.sleep(for:.seconds(120))} catch {return}
                guard let self else {return}
                let now = Date()
                for (id,entry) in self.entries where now.timeIntervalSince(entry.touched) > (entry.completed == nil ? 900 : 86400) {
                    try? self.fm.removeItem(at:entry.folder)
                    self.entries.removeValue(forKey:id)
                }
                if self.entries.isEmpty {self.reaper=nil;return}
            }
        }
    }
    func clear() {
        reaper?.cancel();reaper=nil
        for entry in entries.values { try? fm.removeItem(at: entry.folder) }
        entries.removeAll()
    }

    func pendingSave(_ packet: AttachmentPacket) -> String? {
        guard let entry=entries[packet.id], entry.completed == nil else { return nil }
        return entry.folder.lastPathComponent
    }

    func receive(_ p: AttachmentPacket, desktop: DesktopIO) throws -> String {
        let invalid = LinkError("附件无效或传输已中断，请重新选择。")
        if p.operation == "begin" {
            if let existing = entries[p.id] {
                guard existing.packet.window == p.window, existing.packet.instance == p.instance,
                      existing.packet.name == p.name, existing.packet.size == p.size else {throw invalid}
                return "ready"
            }
            guard !p.name.isEmpty, p.name != ".", p.name != "..",
                  !p.name.contains("/"), !p.name.contains("\\"), !p.name.contains(":"),
                  !p.name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  p.name.utf8.count <= 255, p.size >= 0 else { throw invalid }
            let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions:0o700])
            let file = folder.appendingPathComponent("part")
            try Data().write(to:file)
            entries[p.id] = Entry(packet:p,folder:folder)
            scheduleCleanup()
            return "ready"
        }
        guard var entry = entries[p.id], entry.packet.instance == p.instance, entry.packet.window == p.window, entry.packet.windowTitle == p.windowTitle,
              entry.packet.name == p.name, entry.packet.size == p.size else { throw invalid }
        entry.touched = Date();entries[p.id]=entry
        let partial = entry.folder.appendingPathComponent("part")
        switch p.operation {
        case "cancel":
            try? fm.removeItem(at:entry.folder)
            entries.removeValue(forKey:p.id)
            return "cancelled"
        case "write":
            guard entry.completed == nil, let bytes = p.bytes, !bytes.isEmpty, bytes.count <= 262144,
                  p.offset >= 0, p.offset <= p.size - Int64(bytes.count) else { throw invalid }
            let file = try FileHandle(forUpdating:partial)
            defer {try? file.close()}
            let end = try file.seekToEnd()
            if end == UInt64(p.offset) + UInt64(bytes.count) {
                try file.seek(toOffset:UInt64(p.offset))
                guard try file.read(upToCount:bytes.count) == bytes else {throw invalid}
                return "written"
            }
            guard end == UInt64(p.offset) else {throw invalid}
            try file.write(contentsOf:bytes)
            return "written"
        case "finish":
            if let result = entry.result {return result}
            let len = try partial.resourceValues(forKeys:[.fileSizeKey]).fileSize
            guard len.map(Int64.init) == p.size else {throw invalid}
            let folder = downloads.appendingPathComponent("Sharkode").appendingPathComponent(p.id.uuidString)
            try fm.createDirectory(at:folder,withIntermediateDirectories:true)
            let url = folder.appendingPathComponent(p.name)
            try fm.moveItem(at:partial,to:url)
            try? fm.removeItem(at:entry.folder)
            entry.completed = url
            entry.result = "saved"
            entries[p.id] = entry
            return "saved"
        case "paste":
            guard let file = entry.completed else {throw invalid}
            if entry.result == "saved" || entry.result == "savedOnly" {
                entry.result = (desktop as? MacDesktop)?.pasteAttachment(file, window:p.window, title:p.windowTitle) ?? "savedOnly"
                entries[p.id] = entry
            }
            return entry.result ?? "savedOnly"
        case "verify":
            if entry.result == "inspect", let file = entry.completed,
               (desktop as? MacDesktop)?.attachmentChip(file.lastPathComponent, window:p.window, title:p.windowTitle) == true {
                entry.result = "attached"
                entries[p.id] = entry
            }
            return entry.result ?? "savedOnly"
        case "copyFile":
            guard let file = entry.completed else {throw invalid}
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.writeObjects([file as NSURL]) else {throw invalid}
            return "copied"
        case "detach":
            if entry.result == "removed" {return "removed"}
            guard let file=entry.completed, entry.result == "attached" || entry.result == "inspect",
                  (desktop as? MacDesktop)?.attachmentChip(file.lastPathComponent,window:p.window,title:p.windowTitle,remove:true)==true else {return "manual"}
            entry.result="removed";entries[p.id]=entry;return "removed"
        case "show":
            guard let file = entry.completed, fm.fileExists(atPath:file.path) else {throw LinkError("文件已移动或不存在。")}
            NSWorkspace.shared.activateFileViewerSelecting([file])
            if let finder = NSRunningApplication.runningApplications(withBundleIdentifier:"com.apple.finder").first {
                NSApplication.shared.yieldActivation(to:finder)
                _ = finder.activate(options:[.activateIgnoringOtherApps])
            }
            return "shown"
        default: throw invalid
        }
    }
}
