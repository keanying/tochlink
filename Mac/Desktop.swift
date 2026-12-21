import AppKit
import CryptoKit
import Carbon
import ScreenCaptureKit
import CoreImage
import Vision
import VideoToolbox
import ApplicationServices

// Only accessible control labels enter this classifier; never pass conversation text.
enum AgentControls {
    static let officeClients: Set<String> = ["workbuddy", "豆包工作", "豆包", "doubao", "doubao work", "doubaowork", "千问办公", "qwen work", "qwenwork", "qwenworkcn"]

    static func agentName(_ name: String) -> String? {
        switch name.lowercased() {
        case "cursor": return "Cursor"
        case "opencode", "opencode desktop", "opencode-desktop": return "OpenCode"
        case "antigravity", "antigravity ide", "google antigravity": return "Antigravity"
        case "deepseek harness", "deepseek-harness", "deepseekharness": return "DeepSeek Harness"
        default: return nil
        }
    }

    static func watchIdentityTitle(name: String, bundleID: String, title: String) -> String {
        if bundleID.lowercased() == "com.openai.codex" { return "Codex" }
        if bundleID.lowercased() == "com.openai.chat" { return "ChatGPT" }
        if bundleID == "cn.qwenwork.desktop.mac" { return "千问办公" }
        if let source = agentName(name), ["DeepSeek Harness", "Cursor", "OpenCode", "Antigravity"].contains(source) { return source }
        return title
    }

    static func isOfficeClient(name: String, bundleID: String) -> Bool {
        officeClients.contains(name.lowercased()) || ["com.bot.pc.doubao", "com.work.pc.doubao", "com.tencent.workbuddy.mac", "cn.qwenwork.desktop.mac"].contains(bundleID.lowercased())
    }

    // A Codex shell contains only window chrome. Never infer completion from it.
    static func missingCodexContent(codex: Bool, visited: Int, queued: Int, hasControls: Bool) -> Bool {
        codex && visited == queued && visited <= 32 && !hasControls
    }

    static func isQuestionCard(_ name:String)->Bool {
        let s=name.lowercased().split(whereSeparator:{$0.isWhitespace}).joined(separator:" ")
        return (s.hasPrefix("问题 忽略 ") && s.hasSuffix(" 跳过 发送")) ||
               (s.hasPrefix("question dismiss ") && s.hasSuffix(" skip send"))
    }
    static func state(labels:Set<String>,codex:Bool,inputForm:Bool,permissionDialog:Bool=false,questionCard:Bool=false,completeScan:Bool=false,office:Bool=false,workBuddy:Bool=false,agent:Bool=false,qwen:Bool=false,openCode:Bool=false,cursor:Bool=false,antigravity:Bool=false,chatGPT:Bool=false)->String? {
        if antigravity && labels.isSuperset(of:["copy debug info","retry"]) { return "failed" }
        if !labels.isDisjoint(with:["allow once","approve once","allow this time","允许一次","仅允许一次"]) || (permissionDialog && !labels.isDisjoint(with:["允许","allow","approve","批准"])){return "approval"}
        if cursor && labels.contains("skip") && !labels.isDisjoint(with:["collapse questionnaire","expand questionnaire"]) { return "input_required" }
        if qwen && ["让ai推荐","跳过","提交"].allSatisfy(labels.contains) { return "input_required" }
        if inputForm && !labels.isDisjoint(with:["submit answer","submit answers","submit response","提交答案","提交回答","提交回复"]){return "input_required"}
        if openCode && !labels.isDisjoint(with:["收起问题","展开问题","minimize question","restore question"]) { return "input_required" }
        if openCode && !labels.isDisjoint(with:["停止","stop"]) { return "running" }
        if agent {
            if labels.contains("提问 等待回答") { return "input_required" }
            let decision = !labels.isDisjoint(with: ["approve", "allow", "accept", "run", "批准", "允许", "运行"])
            if decision && !labels.isDisjoint(with: ["reject", "deny", "skip command", "拒绝", "跳过命令"]) { return "approval" }
            if !labels.isDisjoint(with: ["submit answer", "submit answers", "提交答案", "提交回答"]) { return "input_required" }
            if !labels.isDisjoint(with: ["stop agent", "stop response", "stop streaming", "stop generating", "stop generation", "停止生成", "停止回复", "停止任务"]) { return "running" }
            if antigravity && labels.contains("cancel (⌃c)") { return "running" }
            if antigravity && completeScan && labels.contains("antigravity composer ready") { return "idle" }
            if cursor && completeScan && ["fork chat","copy message","start voice input"].allSatisfy(labels.contains) { return "idle" }
            if !labels.isDisjoint(with: ["send", "send message", "send prompt", "发送", "发送消息", "发送提示"]) { return completeScan ? "idle" : nil }
        }
        if office {
            if !labels.isDisjoint(with: ["仅本次允许", "允许本次操作", "批准执行"]) { return "approval" }
            if !labels.isDisjoint(with: ["提交补充信息", "提交回答", "提交答案"]) { return "input_required" }
        }
        if workBuddy {
            if ["上一题", "下一题", "全部跳过"].allSatisfy(labels.contains) { return "input_required" }
            if !labels.isDisjoint(with: ["停止", "发送中…"]) { return "running" }
        }
        if chatGPT && !labels.isDisjoint(with:["stop","停止","停止回答","停止响应"]){return "running"}
        if codex && questionCard{return "input_required"}
        if codex && !labels.isDisjoint(with:["停止","stop"]){return "running"}
        if !labels.isDisjoint(with:["stop generating","stop response","stop streaming","stop generation","停止生成","停止回复"]){return "running"}
        if office && !labels.isDisjoint(with: ["停止执行", "停止任务", "停止回答"]) { return "running" }
        if office {
            // An incomplete scan may still have an unseen stop or approval control.
            let sendLabels: Set<String> = ["发送", "发送消息", "发送提示", "send message", "send prompt"]
            return completeScan && !labels.isDisjoint(with: sendLabels) ? "idle" : nil
        }
        if chatGPT && completeScan && !labels.isDisjoint(with:["send","发送","start voice mode","启动语音模式","开始语音模式","听写","dictate"]){return "idle"}
        if codex && completeScan && !labels.isDisjoint(with:["听写","dictate"]) && !labels.isDisjoint(with:["复制","copy"]){return "idle"}
        if codex && !labels.isDisjoint(with:["发送","send"]){return "idle"}
        if !labels.isDisjoint(with:["send message","send prompt","发送消息","发送提示"]){return "idle"}
        return nil
    }
}

struct FrameContext {
    let display: CGDirectDisplayID
    let bounds: CGRect
    let pid: pid_t
    let window: CGWindowID?
    let target: String
    let captured: Double
    var pinned: String?
    var windowTitle: String?
}

@MainActor
protocol DesktopIO: AnyObject {
    var inputEnabled: Bool { get }
    func capture() async throws -> (Data, FrameContext)
    func windows() async throws -> [WindowTarget]
    func reveal(window: String) async throws
    func capture(window: String) async throws -> (Data, FrameContext)
    func readingFrames(window: String, after: Double, video: Bool) async throws -> [(DesktopFrame, FrameContext)]
    func stopReading()
    func perform(_ gesture: Gesture, on frame: FrameContext) async throws
    func locateInput(on frame: FrameContext) async throws
}

extension DesktopIO {
    func stopReading() {}
    func readingFrames(window: String, after: Double, video: Bool) async throws -> [(DesktopFrame, FrameContext)] {
        let (jpeg, context) = try await capture(window: window)
        return [(DesktopFrame(id: UUID(), jpeg: jpeg, target: context.target, sampledAt: context.captured), context)]
    }
    func reveal(window: String) async throws { throw LinkError("设备无法切换桌面空间。") }
}

@MainActor
final class MacDesktop: DesktopIO {
    var inputEnabled: Bool { AXIsProcessTrusted() }
    private(set) var inputReadBack = false
    private var unconfirmedInsertion: (pid: pid_t, window: CGWindowID?, title: String?, field: AXUIElement, text: String, before: String)?
    private var heldCommand:UUID?
    private var commandTimeout:DispatchSourceTimer?
    private var commandDeadline:DispatchTime = .now()
    private func commandEvent(_ down:Bool)->CGEvent? {
        guard let event=CGEvent(keyboardEventSource:nil,virtualKey:55,keyDown:down) else{return nil}
        event.type = .flagsChanged
        event.flags = down ? .maskCommand : []
        return event
    }
    func releaseCommand(_ owner:UUID?=nil) {
        guard let current=heldCommand,owner==nil || current==owner else{return}
        commandTimeout?.cancel();commandTimeout=nil;heldCommand=nil
        commandEvent(false)?.post(tap:.cghidEventTap)
    }
    func refreshCommand(_ id:UUID)->Bool {
        guard heldCommand==id else{return false}
        // A sleeping Swift task may be coalesced under App Nap. The key-up
        // watchdog must also survive a quiet video stream and idle main loop.
        commandDeadline = .now() + .seconds(5)
        if let timer=commandTimeout {
            timer.schedule(deadline:commandDeadline,repeating:.milliseconds(100),leeway:.milliseconds(5))
        } else {
            let timer=DispatchSource.makeTimerSource(flags:.strict,queue:.main)
            timer.setEventHandler { [weak self] in
                guard let self,self.heldCommand==id,DispatchTime.now()>=self.commandDeadline else{return}
                self.releaseCommand(id)
            }
            commandTimeout=timer
            timer.schedule(deadline:commandDeadline,repeating:.milliseconds(100),leeway:.milliseconds(5))
            timer.resume()
        }
        return true
    }
    private var dragTimeout:Task<Void,Never>?
    func releaseDrag() {
        guard let timeout=dragTimeout else{return}
        timeout.cancel()
        dragTimeout=nil
        if let point=CGEvent(source:nil)?.location {
            CGEvent(mouseEventSource:nil,mouseType:.leftMouseUp,mouseCursorPosition:point,mouseButton:.left)?.post(tap:.cghidEventTap)
        }
    }
    private func renewDrag() {
        dragTimeout?.cancel()
        dragTimeout=Task { [weak self] in
            do {try await Task.sleep(for:.seconds(3))} catch {return}
            self?.releaseDrag()
        }
    }
    private var curtainWindows: Set<CGWindowID> = []
    private var curtainRevision: UInt64 = 0
    func setCurtainWindows(_ ids: Set<CGWindowID>) {
        guard ids != curtainWindows else { return }
        curtainWindows = ids
        curtainRevision &+= 1
        stopReading()
    }
    private func displayFilter(_ display: SCDisplay, _ content: SCShareableContent) -> SCContentFilter {
        SCContentFilter(display: display, excludingWindows: content.windows.filter { curtainWindows.contains($0.windowID) })
    }
    // Reuse enumeration only, never a content filter, a picture or a focus token.
    // A privacy curtain needs the current exclusion list on every new capture.
    private var listedDisplays = [SCDisplay]()
    private var displayExpiry = ContinuousClock.now
    private var displayLookup: Task<Void, Never>?

    // Called only for a paired, accepted offer. Keep display objects briefly,
    // never the list of windows or a filter. No screen or audio sample is read.
    func prepareDisplays() {
        guard curtainWindows.isEmpty, displayLookup == nil, openingStream == nil, readingStream == nil,
              listedDisplays.isEmpty || .now >= displayExpiry else { return }
        let revision = sharingRevision
        displayLookup = Task { [weak self] in
            defer { if self?.sharingRevision == revision { self?.displayLookup = nil } }
            guard !Task.isCancelled, self?.sharingRevision == revision,
                  let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly:true),
                  !Task.isCancelled, let self, self.sharingRevision == revision,
                  self.listedDisplays.isEmpty || .now >= self.displayExpiry else { return }
            self.rememberDisplays(content.displays)
        }
    }

    private func rememberDisplays(_ displays: [SCDisplay]) {
        guard curtainWindows.isEmpty else { return }
        listedDisplays = displays
        displayExpiry = .now + .seconds(3)
    }

    private func recentDisplay(_ id: CGDirectDisplayID, bounds: CGRect) -> SCDisplay? {
        guard curtainWindows.isEmpty, .now < displayExpiry, CGDisplayIsActive(id) > 0,
              CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay, CGDisplayBounds(id) == bounds else { return nil }
        return listedDisplays.first { $0.displayID == id && $0.frame == bounds }
    }

    private func displayID(_ key: String) throws -> CGDirectDisplayID {
        if key == "$main-display" {
            #if SHARKODE_LID
            return LidDesktop.mainScreen()
            #else
            return CGMainDisplayID()
            #endif
        }
        guard key.hasPrefix("$display-"), let id = UInt32(key.dropFirst(9)),
              CGDisplayIsActive(id) > 0, CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay else {
            throw LinkError("显示器已断开，请刷新窗口列表。")
        }
        return id
    }

    private func context(display id: CGDirectDisplayID = CGMainDisplayID()) -> FrameContext {
        let app = NSWorkspace.shared.frontmostApplication
        let pid = app?.processIdentifier ?? 0
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        let visible = (info ?? []).filter { ($0[kCGWindowOwnerPID as String] as? Int32) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 && ($0[kCGWindowAlpha as String] as? Double ?? 1) > 0 }
        var front = visible.first
        if visible.count > 1, inputEnabled,
           let value = attribute(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() {
            let window = value as! AXUIElement
            if let id=number(window),let row=visible.first(where:{ $0[kCGWindowNumber as String] as? UInt32 == id }) {front=row}
            else if let bounds = axBounds(window) {
                let matches = visible.filter { row in
                    guard let data = row[kCGWindowBounds as String] as? NSDictionary else { return false }
                    return CGRect(dictionaryRepresentation: data) == bounds
                }
                let title = attribute(window, kAXTitleAttribute) as? String
                let exact = matches.count == 1 ? matches : matches.filter { ($0[kCGWindowName as String] as? String) == title }
                front = exact.count == 1 ? exact[0] : nil
            }
        }
        return FrameContext(display: id, bounds: CGDisplayBounds(id), pid: pid, window: front?[kCGWindowNumber as String] as? UInt32,
                            target: app?.localizedName ?? "桌面", captured: ProcessInfo.processInfo.systemUptime)
    }

    private var listed = [String: SCWindow]()
    private var chatComposer: WeChatComposer?
    // Electron updates accessibility focus after mouse-up. Do not hold the
    // input queue while it settles. Only text insertion needs this result.
    private var pendingChatFocus: Task<Void, Never>?
    func cancelChatFocus() {
        pendingChatFocus?.cancel()
        pendingChatFocus = nil
    }
    private var focusedField: AXUIElement?
    // A web composer may be replaced between a mobile tap and dictation.
    private var composerTap: (window: CGWindowID, title: String?, x: Double, y: Double)?
    private var focusTitle: String?
    private var remembered: [String: AXUIElement] = [:]

    private var watchCacheLoaded=false
    private var watchHandles=[String:(String,String)]()
    func watchSource(_ id: String, handle: String) -> String? {
        guard watchHandles[id]?.1 == handle, let owner = listed[id]?.owningApplication else { return nil }
        if owner.bundleIdentifier == "cn.qwenwork.desktop.mac" { return "千问办公" }
        if owner.bundleIdentifier == "com.openai.codex" { return "Codex" }
        if owner.bundleIdentifier == "com.work.pc.doubao" { return "豆包工作" }
        return AgentControls.agentName(owner.applicationName) ?? owner.applicationName
    }
    // Doubao Work renders its conversation inside a separate browser process.
    // Inspect the watched window locally and retain only the latest status.
    private func doubaoState(_ window: SCWindow) async -> String? {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        let scale = min(CGFloat(filter.pointPixelScale), 2000 / max(window.frame.width, 1))
        config.width = max(2, Int(window.frame.width * scale))
        config.height = max(2, Int(window.frame.height * scale))
        config.ignoreShadowsSingleWindow = true
        config.showsCursor = false
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else { return nil }
        return await Task.detached(priority: .utility) {
            let request = VNRecognizeTextRequest()
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.regionOfInterest = CGRect(x: 0.20, y: 0.02, width: 0.80, height: 0.94)
            guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return nil as String? }
            var latest: (CGFloat, String)?
            var question = false, answerField = false, composer = false
            for observation in request.results ?? [] {
                guard let raw = observation.topCandidates(1).first?.string else { continue }
                let label = raw.filter { !$0.isWhitespace }
                let y = observation.boundingBox.midY
                if y < 0.35 && label.hasPrefix("自定义描述") { answerField = true }
                if y < 0.35 && label.hasPrefix("发消息或创建任务") { composer = true }
                if label.hasSuffix("正在询问用户"), label.count <= 10 { question = true }
                let state: String
                if label == "正在工作中" || label.range(of: #"^已处理[0-9分秒小时.:]+$"#, options: .regularExpression) != nil { state = "running" }
                else if label.range(of: #"^共用时[0-9分秒小时.:]+[〉>›]?$"#, options: .regularExpression) != nil { state = "idle" }
                else { continue }
                if latest == nil || y < latest!.0 { latest = (y, state) }
            }
            if question && answerField { return "input_required" }
            if latest?.1 == "idle" && !composer { return nil }
            return latest?.1
        }.value
    }
    private var lastWatchRecovery: (pid: pid_t, time: TimeInterval)?
    func observeWatch(_ id:String, handle:String) async -> String? {
        if !watchCacheLoaded { _ = try? await windows() }
        guard let (title,known)=watchHandles[id],known==handle,let w=listed[id],let owner=w.owningApplication else{return nil}
        let pid=owner.processID, wid=w.windowID
        let dynamicTitle = AgentControls.watchIdentityTitle(name: owner.applicationName, bundleID: owner.bundleIdentifier, title: "") != ""
        let workBuddy = owner.bundleIdentifier.lowercased() == "com.tencent.workbuddy.mac"
        let office = AgentControls.isOfficeClient(name: owner.applicationName, bundleID: owner.bundleIdentifier)
        let agent = AgentControls.agentName(owner.applicationName) != nil
        let codex=owner.bundleIdentifier.lowercased()=="com.openai.codex"
        guard let row=info(wid),row[kCGWindowOwnerPID as String] as? pid_t == pid,
              (dynamicTitle || row[kCGWindowName as String] as? String == title) else{return nil}
        if owner.bundleIdentifier == "com.work.pc.doubao" {
            let state = await doubaoState(w)
            guard info(wid)?[kCGWindowName as String] as? String == title else { return nil }
            return state
        }
        let resolve=Self.axWindowNumber
        let now = ProcessInfo.processInfo.systemUptime
        let canRecover = lastWatchRecovery.map { $0.pid != pid || now - $0.time >= 30 } ?? true
        let result = await Task.detached(priority:.utility){ () -> String? in
            func attr(_ el:AXUIElement,_ key:String)->CFTypeRef?{var v:CFTypeRef?;return AXUIElementCopyAttributeValue(el,key as CFString,&v) == .success ? v:nil}
            let app=AXUIElementCreateApplication(pid);AXUIElementSetMessagingTimeout(app,0.08)
            if office || agent {
                // Electron may expose only the window shell until accessibility is requested.
                if (attr(app, "AXManualAccessibility") as? Bool) != true {
                    _ = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                }
            }
            guard let windows=attr(app,kAXWindowsAttribute) as? [AXUIElement],let root=windows.first(where:{ var n:CGWindowID=0;return resolve?($0,&n) == .success && n==wid }),(dynamicTitle || attr(root,kAXTitleAttribute) as? String == title) else{return nil}
            let deadline=ProcessInfo.processInfo.systemUptime+0.45
            var queue=[root],i=0,labels=Set<String>(),qualifiedForm=false,permissionButton=false
            while i<queue.count && i<2400 && ProcessInfo.processInfo.systemUptime<deadline {
                let el=queue[i];i+=1
                let role=attr(el,kAXRoleAttribute) as? String
                if ["AXTextArea","AXTextField","AXRadioGroup","AXComboBox"].contains(role ?? ""){
                    // A blank chat composer is normal. Only an explicitly labelled answer field counts.
                    for key in [kAXTitleAttribute,kAXDescriptionAttribute,"AXPlaceholderValue"]{
                        if let label=attr(el,key) as? String,["your answer","your response","type your answer","enter your answer","你的回答","请输入回答","输入你的答案"].contains(label.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()){qualifiedForm=true}
                    }
                }
                if codex && role=="AXGroup" {
                    // Match the live Codex question card, even while Stop is visible.
                    // Compare locally; never retain or send the question or answer choices.
                    if let name=attr(el,kAXTitleAttribute) as? String,
                       AgentControls.isQuestionCard(name){return "input_required"}
                }
                if role=="AXPopUpButton", AgentControls.agentName(owner.applicationName) == "Antigravity" {
                    for key in [kAXTitleAttribute,kAXDescriptionAttribute] {
                        if let name=attr(el,key) as? String, name.lowercased().hasPrefix("agent permissions preset selector, current:") { labels.insert("antigravity composer ready"); break }
                    }
                }
                if role=="AXCheckBox",owner.applicationName.lowercased()=="cursor",attr(el,kAXDescriptionAttribute) as? String == "Copy message" { labels.insert("copy message") }
                if role=="AXButton" {
                    if [kAXTitleAttribute,kAXDescriptionAttribute].contains(where:{["allow","允许","approve","批准"].contains((attr(el,$0) as? String ?? "").lowercased())}){
                        var parent=el
                        for _ in 0..<10{
                            guard let raw=attr(parent,kAXParentAttribute),CFGetTypeID(raw)==AXUIElementGetTypeID() else{break}
                            parent=raw as! AXUIElement
                            if ["AXDialog","AXSystemDialog","AXSheet"].contains(attr(parent,kAXSubroleAttribute) as? String ?? "") || attr(parent,kAXRoleAttribute) as? String == "AXSheet" || (attr(parent,"AXDOMClassList") as? [String])?.contains("permission-request")==true {permissionButton=true;break}
                        }
                    }
                    for key in [kAXTitleAttribute,kAXDescriptionAttribute]{if let v=attr(el,key) as? String{labels.insert(v.trimmingCharacters(in:.whitespacesAndNewlines).lowercased())}}
                } else if role != "AXTextArea" && role != "AXStaticText" && role != "AXTextField",queue.count<2400 {
                    queue.append(contentsOf:(attr(el,kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(2400-queue.count))
                }
            }
            if AgentControls.missingCodexContent(codex: codex, visited: i, queued: queue.count,
                                                  hasControls: labels.contains { !$0.isEmpty }) {
                // ChatGPT-branded Codex may not support AXManualAccessibility.
                // AXEnhancedUserInterface initializes asynchronously. Rescan on the next poll.
                if canRecover, (attr(app, "AXEnhancedUserInterface") as? Bool) != true {
                    _ = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
                    return "awaiting_accessibility"
                }
                return nil
            }
            return AgentControls.state(labels:labels,codex:codex,inputForm:qualifiedForm,permissionDialog:permissionButton,completeScan:i==queue.count && queue.count<2400,office:office,workBuddy:workBuddy,agent:agent,qwen:owner.bundleIdentifier == "cn.qwenwork.desktop.mac",openCode:AgentControls.agentName(owner.applicationName) == "OpenCode",cursor:owner.applicationName.lowercased()=="cursor",antigravity:AgentControls.agentName(owner.applicationName) == "Antigravity",chatGPT:owner.bundleIdentifier.lowercased()=="com.openai.chat")

        }.value
        if result == "awaiting_accessibility" {
            lastWatchRecovery = (pid, now)
            return nil
        }
        return result
    }
    func windows() async throws -> [WindowTarget] {
        let revision = sharingRevision
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        guard revision == sharingRevision, !Task.isCancelled else { throw CancellationError() }
        rememberDisplays(content.displays)
        var choices: [WindowTarget] = []
        var icons: [pid_t: Data] = [:]
        let ordered = Set((NSWindow.windowNumbers(options: [.allApplications, .allSpaces]) ?? []).map(\.uint32Value))
        var appWindows: [pid_t: [AXUIElement]] = [:]
        var next: [String: SCWindow] = [:]
        for window in content.windows {
            guard window.windowLayer == 0, window.frame.width >= 60, window.frame.height >= 40,
                  let app = window.owningApplication, !app.applicationName.isEmpty else { continue }
            let id = "\(app.processID)/\(window.windowID)"
            guard let process = NSRunningApplication(processIdentifier: app.processID),
                  process.activationPolicy != .prohibited, process.bundleIdentifier != "org.example.community.host" else { continue }
            if appWindows[app.processID] == nil {
                let owner = AXUIElementCreateApplication(app.processID)
                AXUIElementSetMessagingTimeout(owner, 0.15)
                appWindows[app.processID] = attribute(owner, kAXWindowsAttribute) as? [AXUIElement] ?? []
            }
            let matches = matchingWindows(window, in: appWindows[app.processID] ?? [])
            // AX can omit windows on another Space. AppKit's ordered list spans all Spaces
            // and excludes ordered-out backing surfaces still returned by ScreenCaptureKit.
            let switchable = matches.contains(where: isDocumentWindow)
            let orderedDocument = matches.isEmpty && process.activationPolicy == .regular &&
                ordered.contains(window.windowID) && !(window.title ?? "").isEmpty
            guard switchable || orderedDocument else { continue }
            next[id] = window
            if icons[app.processID] == nil, let icon = NSRunningApplication(processIdentifier: app.processID)?.icon {
                let thumb = NSImage(size: NSSize(width: 36, height: 36))
                thumb.lockFocus()
                icon.draw(in: CGRect(x: 0, y: 0, width: 36, height: 36))
                thumb.unlockFocus()
                if let data = thumb.tiffRepresentation { icons[app.processID] = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) }
            }
            let title=window.title ?? ""
            let eligible = !title.isEmpty && (["com.openai.codex","com.openai.chat","com.anthropic.claudefordesktop","com.kangfenmao.cherrystudio","com.microsoft.vscode"].contains(process.bundleIdentifier?.lowercased() ?? "") || AgentControls.isOfficeClient(name: app.applicationName, bundleID: app.bundleIdentifier) || AgentControls.agentName(app.applicationName) != nil || ["windsurf","trae","trae cn","openclaw","openwork","opencode","workbody"].contains(app.applicationName.lowercased()))
            if eligible && watchHandles[id]?.0 != title {
                // Keep the same watch across Host relaunches, never across an AI process restart.
                if let launched=process.launchDate {
                    let bundle = process.bundleIdentifier ?? ""
                    let identityTitle = AgentControls.watchIdentityTitle(name: app.applicationName, bundleID: bundle, title: title)
                    func digest(_ label: String) -> String {
                        let identity = [bundle, String(launched.timeIntervalSince1970.bitPattern), id, label]
                        let bytes = try! JSONEncoder().encode(identity)
                        return SHA256.hash(data: bytes).prefix(16).map { String(format:"%02x",$0) }.joined()
                    }
                    var handle = digest(identityTitle)
                    if bundle.lowercased() == "com.openai.codex" {
                        // Preserve the pre-upgrade handle for the session visible at first launch.
                        // Store only digests, scoped to this process lifetime and window.
                        let defaults = UserDefaults.standard
                        let key = "codexWatchWindowHashes"
                        var hashes = defaults.dictionary(forKey: key) as? [String:String] ?? [:]
                        if let saved = hashes[handle] {
                            handle = saved
                        } else {
                            if hashes.count >= 256 { hashes = hashes.filter { entry in watchHandles.values.contains { $0.1 == entry.value } } }
                            let legacy = digest(title)
                            hashes[handle] = legacy
                            defaults.set(hashes, forKey: key)
                            handle = legacy
                        }
                    }
                    watchHandles[id] = (title, handle)
                } else {watchHandles[id]=(title,UUID().uuidString.replacingOccurrences(of:"-",with:"").lowercased())}
            }
            choices.append(WindowTarget(id: id, app: app.applicationName, title: window.title ?? "", icon: icons[app.processID], watchHandle: eligible ? watchHandles[id]?.1:nil, outsideCurrentSpace: !window.isOnScreen))
        }
        watchHandles=watchHandles.filter{next[$0.key] != nil}
        watchCacheLoaded=true
        listed = next
        remembered = remembered.filter { listed[$0.key] != nil }
        let displays = content.displays.compactMap { screen -> WindowTarget? in
            let id = screen.displayID
            guard id != CGMainDisplayID(), CGDisplayIsActive(id) > 0, CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay else { return nil }
            let name = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id }?.localizedName
            return WindowTarget(id: "$display-\(id)", app: name ?? "副屏", title: "\(screen.width) × \(screen.height)")
        }
        return displays + choices.sorted { ($0.app, $0.title) < ($1.app, $1.title) }
    }

    // Some AX providers expose a window number directly; the system AX bridge
    // can also resolve a window reference. Older systems may lack that bridge.
    private static let axWindowNumber: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError)? = {
        guard let symbol=dlsym(UnsafeMutableRawPointer(bitPattern:-2), "_AXUIElementGetWindow") else {return nil}
        return unsafeBitCast(symbol,to:(@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError).self)
    }()
    private func number(_ window:AXUIElement)->CGWindowID? {
        if let n=attribute(window,"AXWindowNumber") as? NSNumber,n.uint32Value != 0 {return n.uint32Value}
        var n:CGWindowID=0
        guard Self.axWindowNumber?(window,&n) == .success,n != 0 else{return nil}
        return n
    }
    private struct WindowMatchUnavailable:LocalizedError {
        var errorDescription:String? {"暂时无法确认要操作的窗口，请重新选择窗口。"}
    }
    private func matchingWindows(_ window: SCWindow, in elements: [AXUIElement]) -> [AXUIElement] {
        let numbered=elements.filter { number($0)==window.windowID }
        if !numbered.isEmpty {return numbered}
        return elements.filter {
            guard number($0)==nil,axBounds($0) == window.frame else { return false }
            let title = attribute($0, kAXTitleAttribute) as? String ?? ""
            return title.isEmpty || (window.title ?? "").isEmpty || title == window.title
        }
    }

    private func isDocumentWindow(_ element: AXUIElement) -> Bool {
        guard attribute(element, kAXRoleAttribute) as? String == kAXWindowRole,
              let role = attribute(element, kAXSubroleAttribute) as? String else { return false }
        return [kAXStandardWindowSubrole, kAXDialogSubrole, kAXSystemDialogSubrole].contains(role)
    }

    private func info(_ window: CGWindowID) -> [String: Any]? {
        (CGWindowListCopyWindowInfo(.optionIncludingWindow, window) as? [[String: Any]])?.first { $0[kCGWindowNumber as String] as? UInt32 == window }
    }

    private func geometry(_ window: CGWindowID, pid: pid_t) throws -> (CGRect, String) {
        guard NSRunningApplication(processIdentifier: pid)?.isTerminated == false else { throw LinkError("应用已退出，请重新选择窗口。") }
        guard let row = info(window), row[kCGWindowOwnerPID as String] as? pid_t == pid,
              let rect = row[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: rect), !bounds.isEmpty else {
            throw LinkError("窗口已离开桌面。请重新打开窗口列表，点选后可恢复最小化的窗口。")
        }
        return (bounds, row[kCGWindowName as String] as? String ?? "")
    }

    func reveal(window id: String) async throws {
        if listed[id] == nil { _ = try await windows() }
        guard let window = listed[id], let app = window.owningApplication else { throw LinkError("窗口已关闭，请重新选择。") }
        guard inputEnabled else { throw LinkError("请在 Mac 的辅助功能中允许 Sharkode 控制电脑。") }
        // The exact visible front window is already raised. Avoid enumerating
        // every AX document (and reactivating the app) on a normal switch.
        if window.isOnScreen, NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processID,
           context().window == window.windowID, info(window.windowID)?[kCGWindowIsOnscreen as String] as? Bool == true {
            return
        }
        let owner = AXUIElementCreateApplication(app.processID)
        let elements = attribute(owner, kAXWindowsAttribute) as? [AXUIElement] ?? []
        let minimized = matchingWindows(window, in: elements).filter {
            isDocumentWindow($0) && attribute($0, kAXMinimizedAttribute) as? Bool == true
        }
        if !minimized.isEmpty {
            guard minimized.count == 1,
                  AXUIElementSetAttributeValue(minimized[0], kAXMinimizedAttribute as CFString, kCFBooleanFalse) == .success
            else { throw LinkError("应用未能恢复这个最小化窗口，请在 Mac 上打开它。") }
            for _ in 0..<35 {
                if let (bounds, _) = try? geometry(window.windowID, pid: app.processID),
                   let restored = axBounds(minimized[0]), bounds == restored, bounds.size == window.frame.size,
                   attribute(minimized[0], kAXMinimizedAttribute) as? Bool == false { break }
                try await Task.sleep(for: .milliseconds(35))
            }
        }
        let (bounds, title) = try geometry(window.windowID, pid: app.processID)
        let frame = FrameContext(display: CGMainDisplayID(), bounds: bounds, pid: app.processID, window: window.windowID,
            target: title.isEmpty ? app.applicationName : title, captured: ProcessInfo.processInfo.systemUptime, pinned: id, windowTitle: title)
        do { _ = try await prepare(frame, needsCoordinates:false,forceRaise:window.isOnScreen) }
        catch is WindowMatchUnavailable {
            // Selection only authorizes capture. Never inject input on this fallback.
            guard info(window.windowID)?[kCGWindowIsOnscreen as String] as? Bool == true else {throw WindowMatchUnavailable()}
            return
        }
        if !window.isOnScreen { listed.removeValue(forKey:id) }
    }

    func capture(window id: String) async throws -> (Data, FrameContext) {
        if id.hasPrefix("$display-") { return try await captureDisplay(displayID(id)) }
        if !PeerCapture.companion, let active=readingStream, active.id != id {retireCapture()}
        await stoppingReading?.value
        if listed[id] == nil { _ = try await windows() }
        guard let window = listed[id], let app = window.owningApplication else { throw LinkError("窗口已关闭，请重新选择。") }
        func sample(_ target: SCWindow) async throws -> (Data, FrameContext) {
            let (bounds, title) = try geometry(target.windowID, pid: app.processID)
            let frame = FrameContext(display: CGMainDisplayID(), bounds: bounds, pid: app.processID, window: target.windowID,
                                     target: title.isEmpty ? app.applicationName : title, captured: ProcessInfo.processInfo.systemUptime,
                                     pinned: id, windowTitle: title)
            return try await render(SCContentFilter(desktopIndependentWindow: target), frame: frame)
        }
        do { return try await sample(window) }
        catch {
            if PeerCapture.companion {throw error}
            let cause=error as NSError
            if (cause.domain==SCStreamErrorDomain && cause.code == -3802) || cause.domain=="AVFoundationErrorDomain" {retireCapture();await stoppingReading?.value}
            try await Task.sleep(for: .milliseconds(120))
            _ = try await windows()
            guard let refreshed = listed[id] else { throw LinkError("这个窗口已关闭，请重新选择。") }
            guard refreshed.isOnScreen else { throw LinkError("请在窗口列表中再点选一次，以恢复窗口或切换桌面。") }
            do { return try await sample(refreshed) }
            catch {
                // The one-shot screenshot API can refuse a valid window during a stream transition.
                // Use a new window-scoped JPEG frame, retaining its own input context.
                let original=error
                let images=try await readingFrames(window:id,after:0,video:false)
                guard let (frame,context)=images.last,!frame.jpeg.isEmpty else {throw original}
                return (frame.jpeg,context)
            }
        }
    }

    private var sharingRevision: UInt64 = 0
    private var captureRevision: UInt64 = 0
    private var stoppingReading: Task<Void,Never>?
    private var streamDisplay: CGDirectDisplayID?
    private var readingStream: ReadingStream?
    private var openingStream: ReadingStream?
    private var releaseReading: Task<Void, Never>?
    private var releaseDeadline = ContinuousClock.now
    private var cachedDisplay: SCDisplay? // Last single-image capture, independent of video.

    func stopReading() {
        sharingRevision &+= 1
        displayLookup?.cancel()
        displayLookup = nil
        listedDisplays.removeAll()
        cachedDisplay = nil
        retireCapture()
    }

    private func retireCapture() {
        captureRevision &+= 1
        openingStream?.cancelOpening()
        openingStream = nil
        releaseReading?.cancel()
        releaseReading = nil
        streamDisplay = nil
        if let old = readingStream {
            old.cancelOpening()
            let prior = stoppingReading
            stoppingReading = Task { await prior?.value; await old.stop() }
            readingStream = nil
        }
    }

    // Renew one deadline per capture. A 120 Hz viewer used to cancel and
    // allocate a sleeping task on every single read.
    private func keepReading() {
        releaseDeadline = .now + .seconds(2)
        guard releaseReading == nil else { return }
        releaseReading = Task { [weak self] in
            while let until = self?.releaseDeadline {
                do { try await Task.sleep(until: until, clock: .continuous) } catch { return }
                guard !Task.isCancelled, let self else { return }
                if self.releaseDeadline <= .now { self.retireCapture(); return }
            }
        }
    }

    private func checkCapture(_ revision: UInt64) throws {
        guard revision == captureRevision, !Task.isCancelled else { throw CancellationError() }
    }

    private func beginCapture() async throws -> UInt64 {
        retireCapture()
        let revision = captureRevision
        await stoppingReading?.value
        try checkCapture(revision)
        return revision
    }

    private func startCapture(_ stream: ReadingStream, revision: UInt64, display: CGDirectDisplayID? = nil) async throws {
        try checkCapture(revision)
        openingStream = stream
        defer { if openingStream === stream { openingStream = nil } }
        do {
            try await stream.start()
            try checkCapture(revision)
        } catch {
            await stream.stop()
            throw error
        }
        readingStream = stream
        streamDisplay = display
    }

    private func openDisplay(_ id: String, _ frame: FrameContext) async throws {
        let revision = try await beginCapture()
        func validate() throws {
            try checkCapture(revision)
            guard try displayID(id) == frame.display, CGDisplayBounds(frame.display) == frame.bounds else {
                throw LinkError("显示器已更改，请刷新窗口列表。")
            }
        }
        func start(_ filter: SCContentFilter) async throws {
            try validate()
            let stream = try ReadingStream(id:id, filter:filter, bounds:frame.bounds, title:"", video:true)
            try await startCapture(stream, revision:revision, display:frame.display)
        }
        if let pending = displayLookup, recentDisplay(frame.display, bounds:frame.bounds) == nil {
            await pending.value
            try validate()
        }
        if let display = recentDisplay(frame.display, bounds:frame.bounds) {
            do {
                try await start(SCContentFilter(display:display, excludingWindows:[]))
                return
            } catch {
                try validate()
                listedDisplays.removeAll()
            }
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly:true)
        try validate()
        guard let display = content.displays.first(where: { $0.displayID == frame.display }) else {
            throw LinkError("显示器暂不可用。")
        }
        try await start(displayFilter(display, content))
        rememberDisplays(content.displays)
    }

    func readingFrames(window id: String, after: Double, video: Bool) async throws -> [(DesktopFrame, FrameContext)] {
        // Retire every old buffer, but keep the authenticated transport when
        // the only invalidation was replacing the display exclusion filter.
        let curtain = curtainRevision, sharing = sharingRevision
        do {
            return try await readDuringHandoff(id:id, after:after, video:video)
        } catch {
            let changes = curtainRevision &- curtain
            guard changes > 0, sharingRevision &- sharing == changes, !Task.isCancelled,
                  video, id == "$main-display" || id.hasPrefix("$display-") else { throw error }
            // Start the replacement encoder from a fresh independent frame.
            return try await captureFrames(window:id, after:0, video:true)
        }
    }

    private func readDuringHandoff(id: String, after: Double, video: Bool) async throws -> [(DesktopFrame, FrameContext)] {
        #if SHARKODE_LID
        if id == "$main-display", video, LidDesktop.sharing, LidDesktop.enabled {
            let sharing = sharingRevision
            for attempt in 0...6 {
                do { return try await captureFrames(window:id, after:attempt == 0 ? after : 0, video:true) }
                catch {
                    guard !Task.isCancelled, sharingRevision == sharing, LidDesktop.sharing, LidDesktop.enabled,
                          !(error is CancellationError), attempt < 6 else { throw error }
                    _ = LidDesktop.refresh(nativeFailed: attempt > 0 && CGPreflightScreenCaptureAccess())
                    guard LidDesktop.transitioning else { throw error }
                    listedDisplays.removeAll()
                    cachedDisplay = nil
                    let revision = captureRevision
                    try await Task.sleep(for:.milliseconds(240))
                    guard sharing == sharingRevision, revision == captureRevision, LidDesktop.sharing, LidDesktop.enabled else { throw CancellationError() }
                }
            }
        }
        #endif
        return try await captureFrames(window:id, after:after, video:video)
    }

    private func captureFrames(window id: String, after: Double, video: Bool) async throws -> [(DesktopFrame, FrameContext)] {
        try Task.checkCancellation()
        if video && (id == "$main-display" || id.hasPrefix("$display-")) {
            let current = context(display: try displayID(id))
            if streamDisplay != current.display || readingStream?.bounds != current.bounds || readingStream?.matches(id, video:video) != true {
                try await openDisplay(id, current)
            }
            guard let stream = readingStream, streamDisplay == current.display else { throw CancellationError() }
            keepReading()
            let samples = await stream.nextSamples(after:after)
            guard readingStream === stream, !Task.isCancelled else { throw CancellationError() }
            guard try displayID(id) == current.display, CGDisplayBounds(current.display) == current.bounds else {
                listedDisplays.removeAll()
                retireCapture()
                return []
            }
            if let error = stream.activationError { retireCapture(); throw error }
            if samples.isEmpty, after > 0, stream.expired(after:after) {
                retireCapture()
                return []
            }
            return samples.map { sample in
                (DesktopFrame(id:sample.id,jpeg:Data(),target:current.target,avcParameterSets:sample.headers,avcPayload:sample.bytes,sampledAt:sample.time),FrameContext(display:current.display,bounds:current.bounds,pid:current.pid,window:current.window,target:current.target,captured:sample.time))
            }
        }
        if listed[id] == nil { _ = try await windows() }
        guard let window = listed[id], let app = window.owningApplication else { throw LinkError("窗口已关闭，请重新选择。") }
        if readingStream?.matches(id, video:video) != true {
            let revision = try await beginCapture()
            let (bounds, title) = try geometry(window.windowID, pid: app.processID)
            let stream = try ReadingStream(id: id, filter: SCContentFilter(desktopIndependentWindow:window), bounds: bounds, title: title, video: video)
            try await startCapture(stream, revision:revision)
        }
        guard let stream = readingStream, stream.id == id else { throw CancellationError() }
        keepReading()
        let samples = await stream.nextSamples(after:after)
        guard readingStream === stream, !Task.isCancelled else { throw CancellationError() }
        if let error = stream.activationError { retireCapture(); throw error }
        let (bounds, title) = try stream.windowMetadata {
            try geometry(window.windowID, pid: app.processID)
        }
        // Window capture follows the window as it moves. Only a size change
        // invalidates the encoder dimensions. Input uses the current bounds.
        if bounds.size != stream.bounds.size {
            retireCapture()
            return []
        }
        if samples.isEmpty {
            if video {
                // A static single-window stream may stop producing complete buffers.
                // Request a new capture rather than extending an old input token.
                if after > 0, stream.expired(after:after) { retireCapture() }
                return []
            }
            let (jpeg, context) = try await capture(window: id)
            return [(DesktopFrame(id: UUID(), jpeg: jpeg, target: context.target, sampledAt: context.captured), context)]
        }
        let target = title.isEmpty ? app.applicationName : title
        return samples.map { sample in
            let context = FrameContext(display: CGMainDisplayID(), bounds: bounds, pid: app.processID, window: window.windowID,
                                       target: target, captured: sample.time, pinned: id, windowTitle: title)
            let frame = DesktopFrame(id: sample.id, jpeg: video ? Data() : sample.bytes, target: target,
                                     avcParameterSets: sample.headers, avcPayload: video ? sample.bytes : nil, sampledAt: sample.time)
            return (frame, context)
        }
    }

    func capture() async throws -> (Data, FrameContext) {
        try await captureDisplay(displayID("$main-display"))
    }

    private func captureDisplay(_ id: CGDirectDisplayID) async throws -> (Data, FrameContext) {
        guard CGPreflightScreenCaptureAccess() else { throw LinkError("请在 Mac 系统设置中允许 Sharkode 录制屏幕，然后重新开启共享。") }
        let frame = context(display: id)
        if cachedDisplay?.displayID != frame.display || cachedDisplay?.frame != frame.bounds {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            cachedDisplay = content.displays.first { $0.displayID == frame.display }
        }
        guard let display = cachedDisplay else { throw LinkError("显示器暂不可用。") }
        let filter: SCContentFilter
        if curtainWindows.isEmpty { filter = SCContentFilter(display: display, excludingWindows: []) }
        else {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            filter = displayFilter(display, content)
        }
        return try await render(filter, frame: frame)
    }

    private func render(_ filter: SCContentFilter, frame: FrameContext) async throws -> (Data, FrameContext) {
        let config = SCStreamConfiguration()
        config.ignoreShadowsSingleWindow = true
        config.ignoreGlobalClipSingleWindow = true
        let pinned = frame.pinned != nil
        let scale = pinned ? min(CGFloat(filter.pointPixelScale), (PeerCapture.companion ? 960 : 2560) / max(frame.bounds.width, frame.bounds.height))
                           : min(1.5, 1800 / max(frame.bounds.width, frame.bounds.height))
        config.width = max(2, Int(frame.bounds.width * scale))
        config.height = max(2, Int(frame.bounds.height * scale))
        config.showsCursor = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let bitmap = NSBitmapImageRep(cgImage: image)
        for quality in (pinned ? [0.84, 0.62, 0.4] : [0.66, 0.4]) {
            if let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: quality]), jpeg.count < 1_400_000 {
                return (jpeg, frame)
            }
        }
        throw LinkError("画面编码失败。")
    }

    private func location(_ x: Double, _ y: Double, _ bounds: CGRect) throws -> CGPoint {
        guard (0...1).contains(x), (0...1).contains(y) else { throw LinkError("点按位置无效。") }
        return CGPoint(x: bounds.minX + x * (bounds.width - 1), y: bounds.minY + y * (bounds.height - 1))
    }
    private func key(_ code: CGKeyCode, flags: CGEventFlags, pid: pid_t, systemInput:Bool=false) throws {
        try Task.checkCancellation()
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { throw LinkError("无法生成键盘事件。") }
            // A virtual shortcut carries its own modifiers. With no separate
            // modifier-up event, retaining them on key-up leaks into mouse events.
            event.flags = down ? flags : []
            if systemInput && heldCommand != nil {event.flags.insert(.maskCommand)}
            if systemInput {event.post(tap:.cghidEventTap)} else {event.postToPid(pid)}
        }
    }
    private func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success ? value : nil
    }

    private func field(_ pid: pid_t) -> AXUIElement? {
        guard let value = attribute(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func chatClient(_ pid: pid_t) -> Bool {
        let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier?.lowercased()
        return bundle == "com.openai.codex" || bundle == "com.openai.chat"
    }

    private func isAntigravity(_ pid: pid_t) -> Bool {
        NSRunningApplication(processIdentifier: pid)?.bundleIdentifier?.lowercased() == "com.google.antigravity"
    }

    // Antigravity's contenteditable reports AXEditable=false. Identify it by
    // the agent panel, never by the localized label or by a lone text area.
    private func agentMessageInput(_ item: AXUIElement) -> Bool {
        guard attribute(item,kAXRoleAttribute) as? String == kAXTextAreaRole,
              attribute(item,kAXEnabledAttribute) as? Bool != false,
              !["AXSecureTextField","AXSearchField"].contains(attribute(item,kAXSubroleAttribute) as? String ?? ""),
              !["password","search"].contains(attribute(item,"AXDOMInputType") as? String ?? "") else { return false }
        var node = item
        for _ in 0..<12 {
            if attribute(node,"AXDOMIdentifier") as? String == "antigravity.agentSidePanelInputBox" { return true }
            guard let parent = attribute(node,kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            node = parent as! AXUIElement
        }
        return false
    }

    private func codeClient(_ pid:pid_t)->Bool {
        let id=NSRunningApplication(processIdentifier:pid)?.bundleIdentifier?.lowercased()
        return id=="com.microsoft.vscode" || id=="com.microsoft.vscodeinsiders"
    }
    // The same Monaco editor is used for source files and chat. Only the latter
    // has this enclosing input surface. A nearby toolbar/button is not a field.
    private func isCodeComposer(_ item:AXUIElement)->Bool {
        guard [kAXTextAreaRole,kAXTextFieldRole].contains(attribute(item,kAXRoleAttribute) as? String ?? ""),
              attribute(item,kAXSubroleAttribute) as? String != "AXSecureTextField",
              attribute(item,kAXEnabledAttribute) as? Bool != false else {return false}
        var node=item
        for _ in 0..<22 {
            let classes=attribute(node,"AXDOMClassList") as? [String] ?? []
            if classes.contains("chat-input-container") {return true}
            guard let parent=attribute(node,kAXParentAttribute),CFGetTypeID(parent)==AXUIElementGetTypeID() else {break}
            node=parent as! AXUIElement
        }
        return false
    }
    private func codeEditor(in surface:AXUIElement)->AXUIElement? {
        var pending=[surface], found=[AXUIElement](), visits=0
        while let node=pending.popLast() {
            visits+=1; if visits>128 {return nil}
            if isCodeComposer(node) {found.append(node)}
            else {pending.append(contentsOf:attribute(node,kAXChildrenAttribute) as? [AXUIElement] ?? [])}
        }
        return found.count==1 ? found[0]:nil
    }
    private func chatEditor(_ item: AXUIElement) -> Bool {
        guard let role = attribute(item,kAXRoleAttribute) as? String,
              [kAXTextAreaRole,kAXTextFieldRole].contains(role),
              attribute(item,kAXEnabledAttribute) as? Bool != false,
              attribute(item,kAXSubroleAttribute) as? String != "AXSecureTextField" else { return false }
        let classes = attribute(item,"AXDOMClassList") as? [String] ?? []
        let id = attribute(item,"AXDOMIdentifier") as? String
        return classes.contains(where: { $0.lowercased() == "prosemirror" }) || id == "prompt-textarea"
    }

    private func editorAt(_ point: CGPoint, on frame: FrameContext) -> AXUIElement? {
        let app = AXUIElementCreateApplication(frame.pid)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app,Float(point.x),Float(point.y),&hit) == .success,
              let window = attribute(app,kAXFocusedWindowAttribute) else { return nil }
        for _ in 0..<8 {
            guard let item = hit else { break }
            if chatEditor(item), let owner = attribute(item,kAXWindowAttribute), CFEqual(owner,window),
               axBounds(item)?.contains(point) == true { return item }
            if codeClient(frame.pid),let owner=attribute(item,kAXWindowAttribute),CFEqual(owner,window) {
                if isCodeComposer(item),axBounds(item)?.contains(point)==true {return item}
                if (attribute(item,"AXDOMClassList") as? [String])?.contains("monaco-editor")==true,
                   axBounds(item)?.contains(point)==true,let editor=codeEditor(in:item) {return editor}
            }
            guard let parent = attribute(item,kAXParentAttribute), CFGetTypeID(parent)==AXUIElementGetTypeID() else { break }
            hit = (parent as! AXUIElement)
        }
        return nil
    }

    private func focusMatches(_ frame: FrameContext) -> Bool {
        guard let window = frame.window, let title = try? geometry(window, pid: frame.pid).1,
              title == focusTitle, let original = focusedField else { return false }
        let agent = isAntigravity(frame.pid)
        if agent {
            guard agentMessageInput(original),
                  let owner = attribute(original,kAXWindowAttribute),
                  let active = attribute(AXUIElementCreateApplication(frame.pid),kAXFocusedWindowAttribute),
                  CFEqual(owner,active) else { return false }
        }
        let current = field(frame.pid)
        if let current, CFEqual(original, current) { return true }
        if agent, let current, attribute(current,kAXRoleAttribute) as? String == kAXComboBoxRole { return false }
        // Electron can report focus on the window while its text area reports AXFocused.
        guard (agent || (chatClient(frame.pid) && chatEditor(original)) || (codeClient(frame.pid) && isCodeComposer(original))),
              attribute(original,kAXFocusedAttribute) as? Bool == true,
              let owner = attribute(original,kAXWindowAttribute),
              let active = attribute(AXUIElementCreateApplication(frame.pid),kAXFocusedWindowAttribute),
              CFEqual(owner,active) else { return false }
        if let other = current, let role = attribute(other,kAXRoleAttribute) as? String,
           [kAXTextFieldRole,kAXTextAreaRole].contains(role) { return false }
        return true
    }

    private func axBounds(_ item: AXUIElement) -> CGRect? {
        guard let pos = attribute(item, kAXPositionAttribute), CFGetTypeID(pos) == AXValueGetTypeID(),
              let size = attribute(item, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        guard AXValueGetValue(pos as! AXValue, .cgPoint, &p), AXValueGetValue(size as! AXValue, .cgSize, &s) else { return nil }
        return CGRect(origin: p, size: s)
    }

    private func prepare(_ frame: FrameContext, needsCoordinates: Bool = true, forceRaise: Bool = false) async throws -> CGRect {
        guard let id = frame.window else { throw LinkError("窗口已关闭。") }
        let (bounds, _) = try geometry(id, pid: frame.pid)
        guard !needsCoordinates || bounds.size == frame.bounds.size else { throw LinkError("窗口尺寸已改变，请在新画面上重新点按。") }
        if forceRaise || context().window != id {
            let app = AXUIElementCreateApplication(frame.pid)
            // Raising the document behind an active sheet can hide the very dialog the user needs.
            if let active = attribute(app,kAXFocusedWindowAttribute), CFGetTypeID(active) == AXUIElementGetTypeID() {
                let element=active as! AXUIElement
                if attribute(element,"AXModal") as? Bool == true || attribute(element,kAXRoleAttribute) as? String == kAXSheetRole {
                    throw LinkError("请在主屏幕查看并操作弹窗。")
                }
            }
            // AX may omit another Space's windows until that application is active.
            if info(id)?[kCGWindowIsOnscreen as String] as? Bool != true {
                NSRunningApplication(processIdentifier: frame.pid)?.activate()
                AXUIElementSetAttributeValue(app,kAXFrontmostAttribute as CFString,kCFBooleanTrue)
                for _ in 0..<45 {
                    if context().window == id { break }
                    if let list=attribute(app,kAXWindowsAttribute) as? [AXUIElement], list.contains(where:{axBounds($0)==bounds}) { break }
                    try await Task.sleep(for:.milliseconds(35))
                }
            }
            if forceRaise || context().window != id {
                let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
                let numbered=windows.filter { number($0)==id }
                let matches = numbered.isEmpty ? windows.filter { number($0)==nil && axBounds($0)==bounds } : numbered
                let exact = matches.count == 1 ? matches : matches.filter { attribute($0, kAXTitleAttribute) as? String == frame.target }
                guard exact.count == 1 else { throw WindowMatchUnavailable() }
                if attribute(exact[0], kAXMinimizedAttribute) as? Bool == true {
                    AXUIElementSetAttributeValue(exact[0], kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                }
                NSRunningApplication(processIdentifier: frame.pid)?.activate()
                AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                AXUIElementSetAttributeValue(exact[0], kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementPerformAction(exact[0], kAXRaiseAction as CFString)
            }
            // Space switches may finish after the application becomes active.
            for _ in 0..<40 {
                if context().window == id { break }
                try await Task.sleep(for: .milliseconds(30))
            }
        }
        guard context().window == id else { throw LinkError("系统尚未将目标窗口置前，请在整屏视图确认。") }
        let (current, title) = try geometry(id, pid: frame.pid)
        guard title == frame.windowTitle else { throw LinkError("窗口标题已改变，请确认新画面后再操作。") }
        guard !needsCoordinates || current.size == bounds.size else { throw LinkError("窗口大小已改变，请重新点按。") }
        return current
    }

    func locateInput(on frame: FrameContext) async throws {
        await pendingChatFocus?.value
        try Task.checkCancellation()
        try await locateInput(on:frame, requireChatEditor:false)
    }
    private func locateInput(on frame: FrameContext, requireChatEditor: Bool, retryEmpty:Bool = true) async throws {
        guard inputEnabled else { throw LinkError("请在 Mac 系统设置 → 隐私与安全性 → 辅助功能中允许 Sharkode Host。") }
        _ = try await prepare(frame, needsCoordinates: false)
        if let chatComposer, try await chatComposer.matches(frame) {
            focusedField = nil
            return
        }
        chatComposer = nil
        let app = AXUIElementCreateApplication(frame.pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        // Chromium applications may populate their accessibility tree only on request.
        _ = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        guard let value = attribute(app, kAXFocusedWindowAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { throw LinkError("应用没有提供可定位的窗口，请在画面中点选输入位置。") }
        let window = value as! AXUIElement
        let bundle = NSRunningApplication(processIdentifier: frame.pid)?.bundleIdentifier?.lowercased() ?? ""
        let codingClient = ["com.openai.codex", "com.openai.chat", "com.anthropic.claudefordesktop", "com.todesktop.230313mzl4w4u92", "com.microsoft.vscode"].contains(bundle)
        let agent = isAntigravity(frame.pid)
        func editable(_ item: AXUIElement) -> Bool {
            if agent { return agentMessageInput(item) }
            let role = attribute(item, kAXRoleAttribute) as? String
            guard role == kAXTextFieldRole || role == kAXTextAreaRole,
                  attribute(item, kAXSubroleAttribute) as? String != "AXSecureTextField",
                  attribute(item, kAXEnabledAttribute) as? Bool != false else { return false }
            let subrole = attribute(item, kAXSubroleAttribute) as? String
            let kind = attribute(item, "AXDOMInputType") as? String
            if subrole == "AXSearchField" || kind == "search" { return false }
            var settable = DarwinBoolean(false)
            let writable = AXUIElementIsAttributeSettable(item, kAXValueAttribute as CFString, &settable) == .success && settable.boolValue
            if (codeClient(frame.pid) && isCodeComposer(item)) || (chatClient(frame.pid) && chatEditor(item)) || writable || attribute(item, "AXEditable") as? Bool == true { return true }
            return role == kAXTextAreaRole && (bundle == "com.apple.Terminal" || bundle == "com.googlecode.iterm2")
        }
        func belongs(_ item: AXUIElement) -> Bool {
            guard let owner = attribute(item, kAXWindowAttribute) else { return false }
            return CFEqual(owner, window)
        }
        func isComposer(_ item: AXUIElement) -> Bool {
            if agent { return agentMessageInput(item) }
            if codeClient(frame.pid) && isCodeComposer(item) {return true}
            let labels = [kAXPlaceholderValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute, "AXDOMIdentifier"]
                .compactMap { attribute(item, $0) as? String }.joined(separator: " ").lowercased()
            let classes = attribute(item, "AXDOMClassList") as? [String] ?? []
            if codingClient && classes.contains(where: { $0.lowercased() == "prosemirror" }) { return true }
            // Distinguish chat instructions from sidebar search and browser chrome.
            if attribute(item,kAXRoleAttribute) as? String == kAXTextAreaRole && inWebDocument(item) {
                let hints = ["描述你想要构建的内容", "describe what you want to build", "message assistant", "enter to send"]
                if hints.contains(where: labels.contains) { return true }
            }
            return ["ask codex", "give codex", "ask cursor", "message codex", "message chatgpt", "与 codex 对话", "chat-input", "chatinput", "prompt-textarea", "composer", "chat input", "message claude",
                    "ask a follow", "ask anything", "send a message", "reply to", "输入消息", "发送消息",
                    "输入指令", "继续追问", "询问后续", "给 claude", "给 codex"].contains { labels.contains($0) }
        }
        let current = field(frame.pid)
        let currentEditable = current.flatMap { belongs($0) && editable($0) ? $0 : nil }
        if agent, let current, currentEditable == nil,
           [kAXTextFieldRole,kAXTextAreaRole,kAXComboBoxRole].contains(attribute(current,kAXRoleAttribute) as? String ?? "") {
            throw LinkError("请先点选 Antigravity 当前对话的消息框。")
        }
        let saved = agent ? nil : frame.pinned.flatMap { remembered[$0] }
        let chosen: AXUIElement
        if let saved, belongs(saved), editable(saved) { chosen = saved }
        else if let currentEditable, isComposer(currentEditable) { chosen = currentEditable }
        else {
            var stack = [window]
            var visited = 0
            var candidates: [AXUIElement] = []
            var composers: [AXUIElement] = []
            let deadline = ProcessInfo.processInfo.systemUptime + 2.2
            while let item = stack.popLast() {
                if visited >= 4096 || ProcessInfo.processInfo.systemUptime > deadline { throw LinkError("请点选当前对话的消息框。") }
                visited += 1
                if editable(item), belongs(item) {
                    candidates.append(item)
                    if isComposer(item) { composers.append(item) }
                    continue
                }
                var children: CFArray?
                if AXUIElementCopyAttributeValues(item, kAXChildrenAttribute as CFString, 0, 512, &children) == .success,
                   let items = children as? [AXUIElement] { stack.append(contentsOf: items) }
            }
            if composers.count == 1, stack.isEmpty { chosen = composers[0] }
            else if codeClient(frame.pid) && composers.isEmpty { throw LinkError("请点选当前对话的消息框。") }
            else if let currentEditable, candidates.count == 1, composers.isEmpty, stack.isEmpty { chosen = currentEditable }
            else if candidates.count == 1, stack.isEmpty { chosen = candidates[0] }
            else if candidates.isEmpty {
                // A newly enabled Chromium accessibility tree can have a window but no document yet.
                if retryEmpty {
                    try await Task.sleep(for:.milliseconds(250))
                    try await locateInput(on:frame,requireChatEditor:requireChatEditor,retryEmpty:false)
                    return
                }
                throw LinkError("这个窗口未提供可识别的消息框，请在画面中点一下要输入的位置。")
            } else { throw LinkError("这个窗口有多个输入位置。请点一次消息框，之后会记住它。") }
        }
        if requireChatEditor && !isComposer(chosen) { throw LinkError("请点选当前对话的消息框。") }
        if current.map({ CFEqual($0, chosen) }) != true && !(agent && attribute(chosen,kAXFocusedAttribute) as? Bool == true) {
            guard AXUIElementSetAttributeValue(chosen, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
                throw LinkError("这个客户端未允许自动聚焦，请在手机画面里点一次消息框。")
            }
            for _ in 0..<5 {
                if let focused = field(frame.pid), CFEqual(focused, chosen) { break }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        focusedField = chosen
        focusTitle = frame.windowTitle
        guard focusMatches(frame) else { throw LinkError("消息框尚未获得焦点，请点一次输入位置。") }
    }

    private var dockSurfaces: [CGWindowID: SCWindow] = [:]

    private func dockSurface(_ id: CGWindowID, pid: pid_t, display: CGRect) async throws -> SCWindow {
        if let surface = dockSurfaces[id], surface.frame == display, surface.owningApplication?.processID == pid { return surface }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        dockSurfaces = Dictionary(uniqueKeysWithValues: content.windows.filter {
            $0.owningApplication?.processID == pid
        }.map { ($0.windowID, $0) })
        guard let surface = dockSurfaces[id], surface.frame == display else {
            throw LinkError("目标位置被程序坞或系统界面遮挡。")
        }
        return surface
    }

    // During capture, WindowServer can publish the pointer sprite as an on-screen
    // window. Its painted rectangle follows the last event but cannot receive input.
    static func isSystemPointer(_ row: [String: Any]) -> Bool {
        row[kCGWindowLayer as String] as? Int32 == CGWindowLevelForKey(.cursorWindow)
            && row[kCGWindowOwnerName as String] as? String == "Window Server"
            && row[kCGWindowName as String] as? String == "Cursor"
    }

    private func windows(at point: CGPoint) -> [[String: Any]] {
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID) as? [[String:Any]] ?? []
        return rows.filter { row in
            guard let data = row[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation:data),
                  (row[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { return false }
            if let id = row[kCGWindowNumber as String] as? UInt32, curtainWindows.contains(id) { return false }
            return bounds.contains(point) && !Self.isSystemPointer(row)
        }
    }

    // Post only a wheel, directly to the hit window. HID posting also moves the
    // system pointer and restoring it later produces a visible oscillation.
    private func postScroll(at point: CGPoint, frame: FrameContext, bounds: CGRect, amount: Int, pixels: Bool) throws {
        let number: CGWindowID, pid: pid_t, rect: CGRect
        if frame.pinned != nil, let id = frame.window {
            number = id; pid = frame.pid; rect = bounds
        } else {
            let screenPoint = CGPoint(x:point.x,y:CGDisplayBounds(CGMainDisplayID()).maxY-point.y)
            let hit = NSWindow.windowNumber(at:screenPoint,belowWindowWithWindowNumber:0)
            guard hit > 0, let row=info(CGWindowID(hit)),
                  let owner=row[kCGWindowOwnerPID as String] as? pid_t,
                  let raw=row[kCGWindowBounds as String] as? NSDictionary,
                  let area=CGRect(dictionaryRepresentation:raw) else {throw LinkError("未找到可滚动的窗口。")}
            number=CGWindowID(hit); pid=owner; rect=area
        }
        // NSEvent supplies the window number. For a foreign window its CGEvent
        // carries top-left, window-relative coordinates. Setting location after
        // construction would remove the local position used by AppKit hit tests.
        let local = CGPoint(x:point.x-rect.minX, y:CGDisplayBounds(CGMainDisplayID()).maxY-(point.y-rect.minY))
        guard pid > 0, rect.contains(point),
              let wheel = NSEvent.mouseEvent(with:.mouseMoved,location:local,modifierFlags:[],
                timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:Int(number),context:nil,
                eventNumber:0,clickCount:0,pressure:0)?.cgEvent?.copy() else {throw LinkError("无法滚动此区域。")}
        wheel.type = .scrollWheel
        wheel.setIntegerValueField(.scrollWheelEventIsContinuous,value:pixels ? 1 : 0)
        wheel.setIntegerValueField(pixels ? .scrollWheelEventPointDeltaAxis1 : .scrollWheelEventDeltaAxis1,value:Int64(amount))
        wheel.postToPid(pid)
    }

    private func verifyPoint(_ point: CGPoint, frame: FrameContext) async throws {
        guard frame.pinned != nil, let id = frame.window else { return }
        let hits = windows(at: point)
        guard let index = hits.firstIndex(where:{ $0[kCGWindowNumber as String] as? UInt32 == id }) else {
            throw LinkError("目标窗口已移开，请在新画面中点选。")
        }
        if index == 0 { return }
        let covers = hits[..<index]
        let dockPID = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier
        let top = CGDisplayBounds(CGMainDisplayID()).height
        let appKitPoint = CGPoint(x: point.x, y: top - point.y)
        // Screen capture and Dock can both publish a display-sized surface.
        // WeChat's custom controls often have no AX hit. Require the exact
        // receiving window, not just a matching app or its focused window.
        if let capturePID = NSRunningApplication.runningApplications(withBundleIdentifier:"com.apple.screencaptureui").first?.processIdentifier,
           covers.contains(where: { $0[kCGWindowOwnerPID as String] as? pid_t == capturePID }),
           let screen = NSScreen.screens.first(where: { $0.visibleFrame.insetBy(dx:3,dy:3).contains(appKitPoint) }),
           let display = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
           covers.allSatisfy({ row in
               guard let owner = row[kCGWindowOwnerPID as String] as? pid_t,
                     let raw = row[kCGWindowBounds as String] as? NSDictionary else { return false }
               return (owner == capturePID || owner == dockPID) &&
                   CGRect(dictionaryRepresentation:raw) == CGDisplayBounds(display.uint32Value)
           }) {
            guard hits[index][kCGWindowOwnerPID as String] as? pid_t == frame.pid,
                  context().window == id,
                  NSWindow.windowNumber(at:appKitPoint, belowWindowWithWindowNumber:0) == Int(id)
            else { throw LinkError("目标位置被其他窗口遮挡，请关闭遮挡后再点选。") }
            return
        }
        if let dockPID, covers.allSatisfy({ $0[kCGWindowOwnerPID as String] as? pid_t == dockPID }) {
            guard let screen = NSScreen.screens.first(where: { $0.visibleFrame.insetBy(dx: 3, dy: 3).contains(appKitPoint) }),
                  let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                throw LinkError("目标位置被系统界面遮挡，请在窗口内容区域操作。")
            }
            let displayBounds = CGDisplayBounds(number.uint32Value)
            let overlayIDs = covers.compactMap { row -> CGWindowID? in
                guard let rawBounds = row[kCGWindowBounds as String] as? NSDictionary,
                      CGRect(dictionaryRepresentation: rawBounds) == displayBounds else { return nil }
                return row[kCGWindowNumber as String] as? CGWindowID
            }
            let bounds = try geometry(id, pid: frame.pid).0
            // A full-display Dock surface can be transparent over both still text and moving rows.
            // Inspect the covering surface itself. Never infer transparency from matching chat pixels.
            if overlayIDs.count == covers.count {
                for overlayID in overlayIDs {
                    let overlay = try await dockSurface(overlayID, pid: dockPID, display: displayBounds)
                    guard try await WindowPixels.isTransparent(overlay, at: point) else {
                        throw LinkError("目标位置被程序坞或系统界面遮挡。")
                    }
                }
                let currentStack = windows(at: point).prefix(index + 1).compactMap { $0[kCGWindowNumber as String] as? CGWindowID }
                if currentStack == overlayIDs + [id], context().window == id,
                   try geometry(id, pid: frame.pid).0 == bounds { return }
            }
        } else {
            let front = AXUIElementCreateApplication(frame.pid)
            var element: AXUIElement?
            if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(),Float(point.x),Float(point.y),&element) == .success,
               let element, let focused = attribute(front,kAXFocusedWindowAttribute),
               CFEqual(element,focused) || attribute(element,kAXWindowAttribute).map({CFEqual($0,focused)}) == true,
               context().window == id { return }
        }
        throw LinkError("目标位置被其他窗口遮挡，请关闭遮挡后再点选。")
    }

    private static func pointerFlags(_ flags:CGEventFlags)->CGEventFlags {
        var result=flags
        for (mask,left,right) in [(CGEventFlags.maskCommand,55,54),(.maskShift,56,60),(.maskAlternate,58,61),(.maskControl,59,62)] where flags.contains(mask) {
            if !CGEventSource.keyState(.hidSystemState,key:CGKeyCode(left)) &&
               !CGEventSource.keyState(.hidSystemState,key:CGKeyCode(right)) {result.remove(mask)}
        }
        return result
    }

    private func postPadWheel(_ point: CGPoint, dx: Int, dy: Int) throws {
        try Task.checkCancellation()
        guard (-2048...2048).contains(dx),(-2048...2048).contains(dy),let event=CGEvent(scrollWheelEvent2Source:nil,units:.pixel,wheelCount:2,wheel1:Int32(dy),wheel2:Int32(dx),wheel3:0) else {throw LinkError("滚动参数无效。")}
        event.setIntegerValueField(.scrollWheelEventIsContinuous,value:1)
        event.location=point;event.post(tap:.cghidEventTap)
    }

    private func click(_ point: CGPoint, in frame: FrameContext) async throws {
        try await verifyPoint(point,frame:frame)
        try Task.checkCancellation()
        for kind in [CGEventType.leftMouseDown,.leftMouseUp] {
            let event = CGEvent(mouseEventSource:nil,mouseType:kind,mouseCursorPosition:point,mouseButton:.left)
            guard let event else { throw LinkError("无法生成点按事件。") }
            // A plain tap is independent of the last keyboard shortcut. Preserve
            // only modifiers that are actually held on a physical keyboard.
            event.flags = Self.pointerFlags(event.flags)
            if heldCommand != nil {event.flags.insert(.maskCommand)}
            event.setIntegerValueField(.mouseEventClickState,value:1)
            event.post(tap:.cghidEventTap)
        }
    }

    // A web textarea may advertise writable AXSelectedText and silently ignore the setter.
    // Detect the control's actual accessibility tree, including embedded web views in native apps.
    private func inWebDocument(_ field: AXUIElement) -> Bool {
        var current = field
        for _ in 0..<48 {
            if attribute(current,kAXRoleAttribute) as? String == "AXWebArea" { return true }
            guard let parent=attribute(current,kAXParentAttribute), CFGetTypeID(parent)==AXUIElementGetTypeID(),
                  !CFEqual(parent,current) else { break }
            current = parent as! AXUIElement
        }
        return false
    }

    private func selection(_ item:AXUIElement) -> NSRange? {
        guard let v=attribute(item,kAXSelectedTextRangeAttribute),CFGetTypeID(v)==AXValueGetTypeID() else {return nil}
        var r=CFRange()
        guard AXValueGetValue(v as! AXValue,.cfRange,&r),r.location>=0,r.length>=0 else{return nil}
        return NSRange(location:r.location,length:r.length)
    }
    static func confirmsEmptyChatInsertion(before:String, selection:NSRange?, text:String, actual:String) -> Bool {
        guard before=="\n", !text.isEmpty, text != before, let selection, selection.length==0,
              (0...1).contains(selection.location) else {return false}
        return actual==text
    }
    static func confirmsWebInsertion(before:String, selection:NSRange?, text:String, actual:String) -> Bool {
        func normalize(_ s:String)->String { s.replacingOccurrences(of:"\r\n",with:"\n").replacingOccurrences(of:"\r",with:"\n") }
        let old=before as NSString
        if let r=selection, r.location<=old.length, r.length<=old.length-r.location {
            return normalize(old.replacingCharacters(in:r,with:text)) == normalize(actual) && normalize(before) != normalize(actual)
        }
        // Without a selection range, only accept a provable insertion, including in an empty draft.
        let a=normalize(actual), b=normalize(before), t=normalize(text)
        guard !t.isEmpty, a.utf16.count == b.utf16.count+t.utf16.count else {return false}
        let original=Array(b.utf16), result=Array(a.utf16), insertion=Array(t.utf16)
        var prefix=0
        while prefix<original.count && original[prefix]==result[prefix] {prefix+=1}
        var suffix=0
        while suffix<original.count && original[original.count-1-suffix]==result[result.count-1-suffix] {suffix+=1}
        // Repeated characters can admit several insertion points. Use String's substring search
        // only inside the overlap where removal would restore the exact preceding draft.
        let lo=original.count-suffix
        guard lo<=prefix else {return false}
        return (a as NSString).range(of:t,options:.literal,range:NSRange(location:lo,length:prefix-lo+insertion.count)).location != NSNotFound
    }

    // Chromium rich editors can expose their full document through AXStringForRange
    // before AXValue reflects the paste. Only inspect the verified chat composer.
    private func chatDocumentValue(_ item: AXUIElement) -> String? {
        guard let n = attribute(item,kAXNumberOfCharactersAttribute) as? NSNumber,
              (0...65536).contains(n.intValue) else { return nil }
        var range = CFRange(location:0,length:n.intValue)
        guard let parameter = AXValueCreate(.cfRange,&range) else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(item,kAXStringForRangeParameterizedAttribute as CFString,parameter,&value) == .success,
              let string = value as? String, string.utf16.count == n.intValue else { return nil }
        return string
    }

    private func finishInput(on frame: FrameContext, enter: Bool, text: String, before: String?, delay: Duration, web:Bool = false, range:NSRange? = nil) async throws {
        try await Task.sleep(for: delay)
        if let before, let field = focusedField, frame.pinned != nil {
            func confirmed() -> Bool {
                guard let actual=attribute(field,kAXValueAttribute) as? String else {return false}
                // A fresh Codex ProseMirror document exposes a single paragraph
                // terminator through AXValue. Pasting replaces that synthetic LF.
                if web, chatClient(frame.pid), chatEditor(field),
                   Self.confirmsEmptyChatInsertion(before:before,selection:range,text:text,actual:actual) {return true}
                // Monaco's empty native EditContext exposes one synthetic newline at caret zero.
                // It disappears on the first paste. Require the entire new value to match.
                if web, before=="\n", range==NSRange(location:0,length:0), actual==text, actual != before,
                   codeClient(frame.pid), isCodeComposer(field),
                   (attribute(field,"AXDOMClassList") as? [String])?.contains("native-edit-context")==true {return true}
                return web ? Self.confirmsWebInsertion(before:before,selection:range,text:text,actual:actual) : actual != before && actual.contains(text)
            }
            let verifiedChat = web && chatClient(frame.pid) && chatEditor(field)
            var ok=confirmed()
            for _ in 0..<(web ? 16 : 6) where !ok {
                try await Task.sleep(for:.milliseconds(40))
                ok=confirmed()
                if !ok, verifiedChat, let full = chatDocumentValue(field) {
                    ok = Self.confirmsWebInsertion(before:before,selection:range,text:text,actual:full)
                }
            }
            guard ok else {
                unconfirmedInsertion = (frame.pid, frame.window, frame.windowTitle, field, text, before)
                throw LinkError("已尝试输入，尚未按发送。请检查电脑输入框；若已有文字，可直接点画面里的发送。")
            }
            inputReadBack = true
        }
        guard enter else { return }
        let after = context()
        guard frame.pid == after.pid, frame.window == after.window, inputEnabled,
              frame.pinned == nil || focusMatches(frame) else {
            throw LinkError("文字已输入，窗口发生变化。请在画面中确认发送。")
        }
        try key(36, flags: [], pid: frame.pid)
    }

    private func moveWindowPointer(_ x:Double,_ y:Double,bounds:CGRect,window:CGWindowID) throws {
        let point=try location(x,y,bounds)
        try Task.checkCancellation()
        // AppKit hit-tests in desktop coordinates measured from the main screen's bottom.
        let appKitPoint = CGPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).height - point.y)
        if NSWindow.windowNumber(at: appKitPoint, belowWindowWithWindowNumber: 0) == Int(window) {
            guard let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                      mouseCursorPosition: point, mouseButton: .left) else {
                throw LinkError("无法生成指针事件。")
            }
            event.post(tap: .cghidEventTap)
            return
        }
        // A covering window must not receive hover events for the selected window.
        guard CGWarpMouseCursorPosition(point) == .success else {throw LinkError("无法生成指针事件。")}
    }

    private func movePointer(_ x:Double,_ y:Double,bounds:CGRect,frame:FrameContext) async throws {
        let point=try location(x,y,bounds)
        do {try await verifyPoint(point,frame:frame)} catch is LinkError { return }
        try Task.checkCancellation()
        guard let event=CGEvent(mouseEventSource:nil,mouseType:.mouseMoved,mouseCursorPosition:point,mouseButton:.left) else {throw LinkError("无法生成指针事件。")}
        event.post(tap:.cghidEventTap)
    }
    func perform(_ gesture: Gesture, on frame: FrameContext) async throws {
        guard inputEnabled else { throw LinkError("请在 Mac 的辅助功能中允许 Sharkode 控制电脑。") }
        if frame.pinned == nil, CGDisplayIsActive(frame.display) <= 0 || frame.bounds != CGDisplayBounds(frame.display) {
            releaseDrag()
            throw LinkError("显示器已变化，请刷新画面。")
        }
        if case .type = gesture {
            await pendingChatFocus?.value
            try Task.checkCancellation()
        }
        if let (phase,id)=gesture.commandHold {
            guard phase == .down,heldCommand==nil || heldCommand==id,let event=commandEvent(true) else {throw LinkError("⌘ 已被占用，请稍后重试。")}
            try Task.checkCancellation()
            heldCommand=id
            event.post(tap:.cghidEventTap)
            _=refreshCommand(id)
            return
        }
        if case .padRelative(let kind,let dx,let dy)=gesture {
            guard dx.isFinite,dy.isFinite,abs(dx)<=2048,abs(dy)<=2048,
                  let pointer=CGEvent(source:nil)?.location else {throw LinkError("触摸板参数无效。")}
            if kind=="dragUp" {releaseDrag();return}
            let bounds:CGRect
            if let window=frame.window,frame.pinned != nil {
                let live=try geometry(window,pid:frame.pid)
                guard live.0.size==frame.bounds.size,live.1==frame.windowTitle else {throw LinkError("窗口已变化，请刷新画面。")}
                bounds=live.0
            } else {bounds=frame.bounds}
            let x=(pointer.x-bounds.minX)/max(1,bounds.width-1), y=(pointer.y-bounds.minY)/max(1,bounds.height-1)
            let ex=min(1,max(0,x+dx)),ey=min(1,max(0,y+dy))
            if kind=="dragDown" {
                releaseDrag()
                guard bounds.contains(pointer) else {throw LinkError("请先将指针移入目标窗口。")}
                try await verifyPoint(pointer,frame:frame)
                guard let down=CGEvent(mouseEventSource:nil,mouseType:.leftMouseDown,mouseCursorPosition:pointer,mouseButton:.left) else {throw LinkError("无法按下鼠标。")}
                down.post(tap:.cghidEventTap)
                renewDrag()
                return
            }
            if kind=="dragMove" {
                guard dragTimeout != nil else{return}
                if dx != 0 || dy != 0 {
                    let point=try location(ex,ey,bounds)
                    CGEvent(mouseEventSource:nil,mouseType:.leftMouseDragged,mouseCursorPosition:point,mouseButton:.left)?.post(tap:.cghidEventTap)
                }
                renewDrag()
                return
            }
            if kind == "wheel", let id = frame.window, frame.pinned != nil,
               bounds.contains(pointer), NSWorkspace.shared.frontmostApplication?.processIdentifier == frame.pid,
               NSWindow.windowNumber(at: NSPoint(x: pointer.x, y: CGDisplayBounds(CGMainDisplayID()).maxY - pointer.y),
                                     belowWindowWithWindowNumber: 0) == Int(id) {
                // Already verified the live geometry, title and recipient above.
                try postPadWheel(pointer, dx: Int(dx), dy: Int(dy))
                return
            }
            let resolved:Gesture
            if kind=="move", frame.pinned != nil, let window=frame.window {
                try moveWindowPointer(ex,ey,bounds:bounds,window:window)
                return
            }
            if kind=="move" {resolved = .pointerMove(ex,ey)}
            else {
                guard bounds.contains(pointer) else {throw LinkError("请先将指针移入目标窗口。")}
                switch kind {
                case "click":resolved = .click(x,y)
                case "secondary":resolved = .secondaryClick(x,y)
                case "double":resolved = .padDouble(x,y)
                case "drag":resolved = .padDrag(x,y,ex,ey)
                case "wheel":resolved = .padWheel(x,y,Int(dx),Int(dy))
                default:throw LinkError("无效手势。")
                }
            }
            try await perform(resolved,on:frame)
            return
        }
        if case .pointerMove(let x,let y) = gesture, frame.pinned != nil, let id=frame.window {
            guard let live=try? geometry(id,pid:frame.pid),live.0.size==frame.bounds.size,
                  live.1==frame.windowTitle else{return}
            try moveWindowPointer(x,y,bounds:live.0,window:id)
            return
        }
        if case .pointerMove(let x,let y) = gesture, frame.pinned == nil {
            try await movePointer(x,y,bounds:frame.bounds,frame:frame)
            return
        }
        // A Space gesture operates the visible desktop. Do not raise a pinned
        // app first: doing so during Mission Control can undo the previous swipe.
        if case .spaceSwipe(let dir)=gesture {
            guard let code=["←":123,"→":124,"↑":126,"↓":125][dir] else {throw LinkError("无效手势。")}
            if dir == "↑" {
                // Use the system launcher even when Control-Up has been reassigned.
                try Task.checkCancellation()
                let launcher = URL(fileURLWithPath:"/System/Applications/Mission Control.app")
                if FileManager.default.fileExists(atPath:launcher.path), NSWorkspace.shared.open(launcher) {return}
            }
            try key(CGKeyCode(code),flags:.maskControl,pid:frame.pid,systemInput:true)
            return
        }
        let pointing: Bool
        switch gesture { case .type, .manualKey, .manualText: pointing = false; default: pointing = true }
        var hitBounds:CGRect?
        if frame.pinned != nil,let id=frame.window {
            let xy:(Double,Double)?
            switch gesture {
            case .click(let x,let y),.secondaryClick(let x,let y),.padDouble(let x,let y),.padWheel(let x,let y,_,_),.scrollPixels(let x,let y,_),.scroll(let x,let y,_):xy=(x,y)
            default:xy=nil
            }
            if let xy {
                let (b,title)=try geometry(id,pid:frame.pid)
                guard b.size==frame.bounds.size,title==frame.windowTitle else {throw LinkError("窗口已变化，请刷新画面。")}
                let point=try location(xy.0,xy.1,b)
                let appKitPoint = NSPoint(x: point.x, y: CGDisplayBounds(CGMainDisplayID()).maxY - point.y)
                let isWheel: Bool
                switch gesture {
                case .scrollPixels, .padWheel: isWheel = true
                default: isWheel = false
                }
                if isWheel,
                   NSWorkspace.shared.frontmostApplication?.processIdentifier == frame.pid,
                   NSWindow.windowNumber(at: appKitPoint, belowWindowWithWindowNumber: 0) == Int(id) {
                    hitBounds = b
                } else if !isWheel,let top=windows(at:point).first,top[kCGWindowNumber as String] as? UInt32 == id,
                   top[kCGWindowOwnerPID as String] as? pid_t == frame.pid {hitBounds=b}
            }
        }
        let bounds:CGRect
        if let hitBounds {bounds=hitBounds}
        else {bounds = frame.pinned == nil ? frame.bounds : try await prepare(frame, needsCoordinates: pointing)}
        if frame.pinned == nil {
            guard bounds == CGDisplayBounds(frame.display) else {throw LinkError("显示器已变化，请重新点按。")}
        }
        switch gesture {
        case .padRelative: throw LinkError("无效手势。")
        case .pointerMove(let x, let y):
            try await movePointer(x,y,bounds:bounds,frame:frame)
        case .manualKey, .manualText:
            let now=context()
            guard frame.pid > 0, now.pid == frame.pid, now.window == frame.window else { throw LinkError("前台窗口已切换，请确认画面后再发送。") }
            if case .manualKey(let name) = gesture {
                let keys:[String:CGKeyCode]=["a":0,"b":11,"c":8,"d":2,"e":14,"f":3,"g":5,"h":4,"i":34,"j":38,"k":40,"l":37,"m":46,"n":45,"o":31,"p":35,"q":12,"r":15,"s":1,"t":17,"u":32,"v":9,"w":13,"x":7,"y":16,"z":6,"1":18,"2":19,"3":20,"4":21,"5":23,"6":22,"7":26,"8":28,"9":25,"0":29,"-":27,"=":24,"[":33,"]":30,"\\":42,";":41,"'":39,",":43,".":47,"/":44,"`":50,"F1":122,"F2":120,"F3":99,"F4":118,"F5":96,"F6":97,"F7":98,"F8":100,"F9":101,"F10":109,"F11":103,"F12":111,"←":123,"→":124,"↑":126,"↓":125,"⌫":51,"↩":36,"Esc":53,"Tab":48,"space":49,"Home":115,"End":119,"Del":117,"PgUp":116,"PgDn":121]
                if name=="inputSource" {
                    func property(_ source:TISInputSource,_ key:CFString)->AnyObject? {
                        guard let ptr=TISGetInputSourceProperty(source,key) else{return nil}
                        return Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue()
                    }
                    let current=TISCopyCurrentKeyboardInputSource().takeRetainedValue()
                    func chinese(_ src:TISInputSource)->Bool {(property(src,kTISPropertyInputSourceLanguages) as? [String])?.contains(where:{$0.hasPrefix("zh")})==true}
                    let query=[kTISPropertyInputSourceIsEnabled as String:true,kTISPropertyInputSourceIsSelectCapable as String:true] as CFDictionary
                    let sources=TISCreateInputSourceList(query,false).takeRetainedValue() as NSArray
                    let next=sources.compactMap{ $0 as! TISInputSource? }.first{ src in
                        guard property(src,kTISPropertyInputSourceCategory) as? String == kTISCategoryKeyboardInputSource as String else{return false}
                        return chinese(current) ? (property(src,kTISPropertyInputSourceLanguages) as? [String])?.contains(where:{$0.hasPrefix("en")})==true : chinese(src)
                    }
                    guard let next,TISSelectInputSource(next)==noErr else{throw LinkError("请先在 Mac 的键盘设置中添加中文和英文输入法。")}
                    return
                }
                let parts=name.components(separatedBy:"|")
                let modifiers:[String:CGEventFlags]=["⌘":.maskCommand,"⌥":.maskAlternate,"⌃":.maskControl,"⇧":.maskShift]
                guard let last=parts.last,let code=keys[last],parts.dropLast().allSatisfy({modifiers[$0] != nil}) else {throw LinkError("无效手势。")}
                try key(code,flags:parts.dropLast().reduce(CGEventFlags()){ $0.union(modifiers[$1]!) },pid:frame.pid,systemInput:true)
            } else if case .manualText(let text) = gesture {
                guard !text.isEmpty, text.utf8.count <= 4096, !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {throw LinkError("文字长度无效。")}
                for scalar in text.unicodeScalars {
                    let units = Array(String(scalar).utf16)
                    for down in [true,false] {
                        guard let event = CGEvent(keyboardEventSource:nil,virtualKey:0,keyDown:down) else {throw LinkError("无法生成键盘事件。")}
                        event.keyboardSetUnicodeString(stringLength:units.count,unicodeString:units)
                        event.postToPid(frame.pid)
                    }
                }
            }
        case .padDrag(let x,let y,let ex,let ey):
            let start=try location(x,y,bounds), end=try location(ex,ey,bounds)
            var last=start
            try await verifyPoint(start,frame:frame)
            guard let down=CGEvent(mouseEventSource:nil,mouseType:.leftMouseDown,mouseCursorPosition:start,mouseButton:.left),
                  let up=CGEvent(mouseEventSource:nil,mouseType:.leftMouseUp,mouseCursorPosition:start,mouseButton:.left) else {throw LinkError("无法生成点按事件。")}
            down.post(tap:.cghidEventTap)
            defer {up.location=last;up.post(tap:.cghidEventTap)}
            for i in 1...12 {
                try await Task.sleep(for:.milliseconds(8))
                let t=CGFloat(i)/12, p=CGPoint(x:start.x+(end.x-start.x)*t,y:start.y+(end.y-start.y)*t)
                try await verifyPoint(p,frame:frame)
                last=p;CGEvent(mouseEventSource:nil,mouseType:.leftMouseDragged,mouseCursorPosition:p,mouseButton:.left)?.post(tap:.cghidEventTap)
            }
        case .padDouble(let x,let y):
            let point=try location(x,y,bounds)
            for n in 1...2 {
                try await verifyPoint(point,frame:frame)
                for k in [CGEventType.leftMouseDown,.leftMouseUp] {
                    let e=CGEvent(mouseEventSource:nil,mouseType:k,mouseCursorPosition:point,mouseButton:.left)
                    e?.setIntegerValueField(.mouseEventClickState,value:Int64(n));e?.post(tap:.cghidEventTap)
                }
            }
        case .padRotate(let clockwise):
            let now=context()
            guard now.pid==frame.pid,now.window==frame.window,
                  let menu=attribute(AXUIElementCreateApplication(frame.pid),kAXMenuBarAttribute) else {throw LinkError("当前应用没有提供旋转菜单。")}
            let names:Set<String>=clockwise ? ["Rotate Right","Rotate Clockwise","向右旋转","顺时针旋转"]:["Rotate Left","Rotate Counterclockwise","向左旋转","逆时针旋转"]
            var stack=[menu as! AXUIElement],budget=1200
            while let el=stack.popLast(),budget>0 {
                budget-=1
                if let title=attribute(el,kAXTitleAttribute) as? String,names.contains(title),
                   attribute(el,kAXRoleAttribute) as? String=="AXMenuItem",attribute(el,kAXEnabledAttribute) as? Bool==true,
                   AXUIElementPerformAction(el,kAXPressAction as CFString) == .success {return}
                stack.append(contentsOf:attribute(el,kAXChildrenAttribute) as? [AXUIElement] ?? [])
            }
            throw LinkError("当前应用没有提供旋转菜单。")
        case .spaceSwipe:return
        case .secondaryClick(let x,let y):
            let point=try location(x,y,bounds)
            try await verifyPoint(point,frame:frame)
            for kind in [CGEventType.rightMouseDown,.rightMouseUp] {
                CGEvent(mouseEventSource:nil,mouseType:kind,mouseCursorPosition:point,mouseButton:.right)?.post(tap:.cghidEventTap)
            }
        case .padWheel(let x,let y,let dx,let dy):
            let point=try location(x,y,bounds)
            if hitBounds == nil {try await verifyPoint(point,frame:frame)}
            try postPadWheel(point, dx: dx, dy: dy)
        case .click(let x, let y):
            let point = try location(x, y, bounds)
            let isChat = frame.pinned != nil && (chatClient(frame.pid) || codeClient(frame.pid))
            if isChat {
                let app = AXUIElementCreateApplication(frame.pid)
                _ = AXUIElementSetAttributeValue(app,"AXManualAccessibility" as CFString,kCFBooleanTrue)
            }
            cancelChatFocus()
            composerTap = nil
            // The focused AX window may already be correct while an ordinary
            // document is still physically in front during app activation.
            if hitBounds == nil, let id = frame.window, frame.pinned != nil {
                let stack = windows(at: point)
                if let index = stack.firstIndex(where: { $0[kCGWindowNumber as String] as? UInt32 == id }), index > 0,
                   stack[..<index].allSatisfy({ $0[kCGWindowLayer as String] as? Int == 0 }) {
                    let raised = try await prepare(frame, forceRaise:true)
                    guard raised == bounds else {throw LinkError("窗口已移动，请在新画面中点选。")}
                    for _ in 0..<6 {
                        if windows(at:point).first?[kCGWindowNumber as String] as? UInt32 == id {break}
                        try await Task.sleep(for:.milliseconds(20))
                    }
                }
            }
            try await click(point,in:frame)
            chatComposer = nil
            if isChat, let window = frame.window, let id = frame.pinned {
                focusedField = nil
                focusTitle = nil
                remembered[id] = nil
                pendingChatFocus = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(45)) } catch { return }
                    guard let self, !Task.isCancelled,
                          NSWorkspace.shared.frontmostApplication?.processIdentifier == frame.pid,
                          let live = try? self.geometry(window, pid: frame.pid),
                          live.0 == bounds, live.1 == frame.windowTitle else { return }
                    if let editor = self.editorAt(point, on: frame) {
                        self.focusedField = editor
                        self.composerTap = (window, frame.windowTitle, x, y)
                    } else if let field = self.field(frame.pid),
                              self.chatEditor(field) || (self.codeClient(frame.pid) && self.isCodeComposer(field)),
                              self.axBounds(field)?.contains(point) == true {
                        self.focusedField = field
                    }
                    self.remembered[id] = self.focusedField
                    self.focusTitle = live.1
                }
            } else if frame.pinned != nil {
                try await Task.sleep(for: .milliseconds(45))
                focusedField = field(frame.pid)
                if let id = frame.pinned {
                    remembered[id] = focusedField
                    let role = focusedField.flatMap { attribute($0,kAXRoleAttribute) as? String }
                    if role != kAXTextFieldRole && role != kAXTextAreaRole, let window = listed[id] {
                        chatComposer = try await WeChatComposer(window:window,point:CGPoint(x:x,y:y),frame:frame)
                        if chatComposer != nil { focusedField = nil }
                    }
                }
                focusTitle = frame.window.flatMap { try? geometry($0, pid: frame.pid).1 }
            }
        case .scroll(let x, let y, let delta):
            guard (-10...10).contains(delta) else { throw LinkError("滚动参数无效。") }
            let point = try location(x,y,bounds)
            try await verifyPoint(point,frame:frame)
            try Task.checkCancellation()
            try postScroll(at:point,frame:frame,bounds:bounds,amount:delta,pixels:false)
        case .scrollPixels(let x, let y, let fraction):
            guard (-12_000...12_000).contains(fraction) else { throw LinkError("滚动距离无效。") }
            let point = try location(x, y, bounds)
            // The compositor already identified the recipient at this point.
            // Only the fallback may have raised a window or suspended for an overlay.
            if hitBounds == nil {
                try await verifyPoint(point, frame: frame)
            }
            let distance = Int((Double(fraction) * bounds.height / 10_000).rounded())
            try Task.checkCancellation()
            guard frame.pinned == nil || (hitBounds != nil && NSWorkspace.shared.frontmostApplication?.processIdentifier == frame.pid) || context().window == frame.window else {throw LinkError("当前窗口已切换。")}
            guard distance != 0 else {return}
            try postScroll(at:point,frame:frame,bounds:bounds,amount:distance,pixels:true)
        case .type(let text, let enter):
            let now=context()
            guard frame.pid > 0, now.pid == frame.pid, now.window == frame.window else { throw LinkError("前台窗口已切换，请确认画面后再发送。") }
            guard !text.isEmpty, text.utf8.count <= 12000 else { throw LinkError("文字长度应为 1 至 12000 字节。") }
            let opaque = frame.pinned == nil ? nil : chatComposer
            if let opaque {
                guard try await opaque.matches(frame) else { throw LinkError("微信会话已改变，请点选当前会话的消息框。") }
                if let focused = field(frame.pid) {
                    let role = attribute(focused,kAXRoleAttribute) as? String
                    if role == kAXTextFieldRole || role == kAXTextAreaRole {
                        throw LinkError("微信的输入焦点已变更，请重新点选消息框。")
                    }
                }
                let point = try location(opaque.point.x,opaque.point.y,bounds)
                try await click(point,in:frame)
                try await Task.sleep(for:.milliseconds(65))
                guard try await opaque.matches(frame), context().window == frame.window else { throw LinkError("微信会话已改变，请重新点选。") }
            } else if frame.pinned != nil {
                if isAntigravity(frame.pid), !focusMatches(frame) {
                    // A phone tap can retain its focus token after the web view
                    // replaces its DOM node. Re-resolve only in the same window.
                    guard focusTitle == nil || focusTitle == frame.windowTitle else {
                        throw LinkError("Antigravity 对话已变化，请重新点选消息框。")
                    }
                    try await locateInput(on:frame, requireChatEditor:true)
                } else if (chatClient(frame.pid) || codeClient(frame.pid)), !focusMatches(frame) {
                    if let tap = composerTap {
                        guard tap.window == frame.window, tap.title == frame.windowTitle,
                              let editor = editorAt(try location(tap.x,tap.y,bounds),on:frame) else {
                            throw LinkError("请点选当前对话的消息框。")
                        }
                        if let other = field(frame.pid), !CFEqual(other,editor),
                           let role = attribute(other,kAXRoleAttribute) as? String,
                           [kAXTextFieldRole,kAXTextAreaRole].contains(role) {
                            throw LinkError("请点选当前对话的消息框。")
                        }
                        _ = AXUIElementSetAttributeValue(editor,kAXFocusedAttribute as CFString,kCFBooleanTrue)
                        focusedField=editor
                        focusTitle=frame.windowTitle
                        for _ in 0..<6 where !focusMatches(frame) { try await Task.sleep(for:.milliseconds(25)) }
                    } else {
                        // After navigation, resolve the current conversation from the fresh frame.
                        try await locateInput(on:frame, requireChatEditor:true)
                    }
                }
                guard focusMatches(frame) else {
                    throw LinkError("输入焦点已变化或应用未提供焦点。请在手机上重新点选输入框；必要时使用整屏模式。")
                }
            }
            inputReadBack = false
            let before = frame.pinned == nil ? nil : focusedField.flatMap { item in
                (attribute(item,kAXValueAttribute) as? String) ?? (chatClient(frame.pid) && chatEditor(item) ? chatDocumentValue(item) : nil)
            }
            if let prior = unconfirmedInsertion, prior.pid == frame.pid, prior.window == frame.window, prior.text == text {
                guard frame.pinned != nil, frame.windowTitle == prior.title, let editor = focusedField,
                      CFEqual(editor, prior.field), focusMatches(frame), before == text, prior.before != text else {
                    throw LinkError("已阻止重复粘贴。请检查电脑画面，直接点输入框旁的发送按钮。")
                }
                if enter { try key(36, flags: [], pid: frame.pid) }
                inputReadBack = true
                unconfirmedInsertion = nil
                return
            }
            let bundle = NSRunningApplication(processIdentifier:frame.pid)?.bundleIdentifier?.lowercased() ?? ""
            let webField = frame.pinned != nil && (isAntigravity(frame.pid) || (focusedField.map(inWebDocument) ?? false))
            let range = webField ? focusedField.flatMap(selection) : nil
            if webField, let field=focusedField {
                guard [kAXTextAreaRole,kAXTextFieldRole].contains(attribute(field,kAXRoleAttribute) as? String ?? ""),
                      attribute(field,kAXSubroleAttribute) as? String != "AXSecureTextField",
                      attribute(field,"AXDOMInputType") as? String != "password",before != nil else { throw LinkError("请点选当前对话的消息框。") }
            }
            let webEditor = webField || ["com.openai.codex","com.anthropic.claudefordesktop","com.todesktop.230313mzl4w4u92","com.microsoft.vscode"].contains(bundle)
            // Insert at the actual selection. This also works in apps that expose
            // an editable field but have no Paste menu item or Command-V shortcut.
            if !webEditor, frame.pinned != nil, let item = focusedField {
                let key = kAXSelectedTextAttribute as CFString
                var writable = DarwinBoolean(false)
                if AXUIElementIsAttributeSettable(item, key, &writable) == .success && writable.boolValue {
                    let applied = AXUIElementSetAttributeValue(item, key, text as CFString)
                    if applied == .success {
                        try await finishInput(on: frame, enter: enter, text: text, before: before, delay: .milliseconds(75))
                        return
                    }
                    if applied != .attributeUnsupported && applied != .notImplemented {
                        throw LinkError("目标控件没有确认写入，请在画面中检查草稿。")
                    }
                }
            }
            let board = NSPasteboard.general
            // Keep complex clipboard items intact when restoring after the paste.
            let saved = (board.pasteboardItems ?? []).map { item in
                item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
            }
            board.clearContents()
            guard board.setString(text, forType: .string) else { throw LinkError("写入粘贴板失败。") }
            var stamp = board.changeCount
            defer {
                if board.changeCount == stamp {
                    let items = saved.map { entries in
                        let item = NSPasteboardItem()
                        for (type, bytes) in entries { item.setData(bytes, forType: type) }
                        return item
                    }
                    board.clearContents()
                    if !items.isEmpty { board.writeObjects(items) }
                }
            }
            guard frame.pinned == nil || (context().window == frame.window && (opaque != nil || focusMatches(frame))) else {
                throw LinkError("请点选当前对话的消息框。")
            }
            try key(9, flags: .maskCommand, pid: frame.pid)
            if let opaque {
                // The chat editor supports standard editing commands, even when
                // its accessibility tree exposes no text control. Read the draft
                // back locally before Return, including paragraphs beyond the viewport.
                try await Task.sleep(for:.milliseconds(250))
                guard try await opaque.matches(frame), context().window == frame.window, board.changeCount == stamp else {
                    throw LinkError("微信输入环境已变化，请在画面中检查草稿。")
                }
                try key(0,flags:.maskCommand,pid:frame.pid) // Select All in the composer
                try key(8,flags:.maskCommand,pid:frame.pid) // Copy
                for _ in 0..<16 where board.changeCount == stamp {
                    try await Task.sleep(for:.milliseconds(25))
                }
                guard context().window == frame.window else { throw LinkError("微信窗口已切换，请检查草稿。") }
                try key(124,flags:[],pid:frame.pid) // Collapse the selection
                let copiedAt = board.changeCount
                guard copiedAt != stamp, let copied = board.string(forType:.string),
                      copied.replacingOccurrences(of:"\r\n",with:"\n") == text.replacingOccurrences(of:"\r\n",with:"\n") else {
                    throw LinkError("请检查微信消息框，当前文字与这次草稿不一致。手机草稿已保留。")
                }
                stamp = copiedAt
                inputReadBack = true
                if enter {
                    guard try await opaque.matches(frame), context().window == frame.window, inputEnabled else {
                        throw LinkError("文字已输入，微信会话发生变化。请在画面中确认。")
                    }
                    try key(36,flags:[],pid:frame.pid)
                }
            } else {
                try await finishInput(on: frame, enter: enter, text: text, before: before, delay: .milliseconds(350), web:webField, range:range)
            }
        }
    }
}

// Raw AVC size, before the encrypted relay envelope or RTP packetization.
// Original/HD keyframes routinely exceed the JPEG history budget. Reserve
// room for the keyframe and its references without growing the queue forever.
struct CaptureFrameBudget {
    static let maxUnit = WindowVideoSample.maxUnitBytes
    static func history(video:Bool, mediaTrack:Bool, highQuality:Bool, detailed:Bool)->Int {
        if video && (mediaTrack || highQuality) {return mediaTrack ? 2_500_000 : 1_800_000}
        return detailed ? 1_200_000 : 480_000
    }
}

// Only the serial producer calls this. A picture-loss request may follow
// joining a stream, so a single request must not lower text quality.
struct DirectVideoBudget {
    private var lastRefresh = -Double.infinity
    private var changed = -Double.infinity
    private var current: Int?
    mutating func rate(compact: Bool, refresh: Bool, now: Double, manualRate:Int?=nil, oversized:Bool=false, weak:Bool=false) -> Int? {
        let maximum = manualRate ?? (weak ? 950_000 : compact ? 1_650_000 : 4_000_000)
        let minimum = manualRate == nil ? (compact ? 700_000 : 1_800_000) : 4_000_000
        if oversized {
            current=max(minimum,(current ?? maximum)/2)
            lastRefresh=now
            changed=now
        } else if refresh {
            if now - lastRefresh < 2 && now - changed >= 1 {
                current = max(minimum, (current ?? maximum) * 3 / 4)
                changed = now
            }
            lastRefresh = now
        } else if let rate = current, rate < maximum, now - lastRefresh >= 4, now - changed >= 2 {
            current = min(maximum, rate + maximum / 8)
            changed = now
        }
        return current
    }
}

// Direct and relay streams keep at most one raw source buffer per active capture.
// Keep a short refresh interval on direct paths for input, handover and loss detection.
// Compare NV12 before encoding. Dropping an encoded reference would break the next P-frame.
struct VideoPictureGate {
    // One second at 150% of the target bit rate, expressed in bytes.
    static func burstBytes(_ bitsPerSecond: Int) -> Int { bitsPerSecond * 3 / 16 }

    static func needsKeyframe(economy: Bool, gap: Double, age: Double, refresh: Bool) -> Bool {
        refresh || gap > (economy ? 1.5 : 0.25) || age >= (economy ? 1.5 : 0.45)
    }

    private var previous: CVPixelBuffer?
    private var sentAt = -Double.infinity
    private(set) var repeated = false

    // Only used when the native stream falls silent. Manual quality modes
    // don't normally keep a reference, so remember one just for this gap.
    mutating func unchangedDuringGap(_ buffer: CVPixelBuffer, automatic: Bool) -> Bool {
        defer { if !automatic { previous = buffer } }
        return previous.map { Self.equal($0, buffer) } ?? false
    }

    mutating func accepts(_ buffer: CVPixelBuffer, now: Double, refresh: Bool, direct: Bool = false) -> Bool {
        repeated = false
        if !refresh, now >= sentAt, let previous {
            let elapsed = now - sentAt
            // Keep the relay's original idle renewal. A direct receiver also
            // needs regular fresh samples while a link is being handed over.
            if (direct || elapsed < 1.5) && Self.equal(previous, buffer) {
                guard elapsed >= (direct ? 0.1 : 1.5) else { return false }
                repeated = true
            }
        }
        previous = buffer
        sentAt = now
        return true
    }

    private static func equal(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Bool {
        guard a !== b, CVPixelBufferGetPlaneCount(a)==2, CVPixelBufferGetPlaneCount(b)==2,
              CVPixelBufferGetPixelFormatType(a)==kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetPixelFormatType(a)==CVPixelBufferGetPixelFormatType(b),
              CVPixelBufferLockBaseAddress(a,.readOnly)==kCVReturnSuccess else {return false}
        defer {CVPixelBufferUnlockBaseAddress(a,.readOnly)}
        guard CVPixelBufferLockBaseAddress(b,.readOnly)==kCVReturnSuccess else {return false}
        defer {CVPixelBufferUnlockBaseAddress(b,.readOnly)}
        for plane in 0..<2 {
            let height=CVPixelBufferGetHeightOfPlane(a,plane)
            let width=CVPixelBufferGetWidthOfPlane(a,plane)
            let bytes=width*(plane==0 ? 1 : 2)
            let strideA=CVPixelBufferGetBytesPerRowOfPlane(a,plane)
            let strideB=CVPixelBufferGetBytesPerRowOfPlane(b,plane)
            guard width==CVPixelBufferGetWidthOfPlane(b,plane),height==CVPixelBufferGetHeightOfPlane(b,plane),
                  bytes>0,height>0,bytes<=strideA,bytes<=strideB,
                  let left=CVPixelBufferGetBaseAddressOfPlane(a,plane),
                  let right=CVPixelBufferGetBaseAddressOfPlane(b,plane) else {return false}
            if strideA == bytes, strideB == bytes {
                if memcmp(left, right, bytes * height) != 0 { return false }
            } else {
                for row in 0..<height {
                    if memcmp(left.advanced(by:row*strideA),right.advanced(by:row*strideB),bytes) != 0 {return false}
                }
            }
        }
        return true
    }
}

// Capture queue only. A viewer waiting for new video supplies the clock.
// No extra polling while the screen is quiet or nobody is reading.
struct VideoGapRecovery {
    private(set) var generation: UInt64 = 0
    private var lastLive = -Double.infinity
    private var lastChange = -Double.infinity
    private var consecutive = 0
    private var openingActive = false
    private var attempts = 0
    private var recent = [Double]()

    mutating func live(at now: Double) {
        generation &+= 1
        openingActive = false
        lastLive = now
        attempts = 0
    }

    mutating func changed(at now: Double) {
        consecutive = now - lastChange < 0.095 ? min(3, consecutive + 1) : 1
        lastChange = now
    }

    mutating func supplemental() {
        openingActive = generation == 0
    }

    mutating func quiet() {
        openingActive = false
        consecutive = 0
        lastChange = -.infinity
    }

    mutating func reserve(at now: Double, needsFirst: Bool, refresh: Bool) -> UInt64? {
        let moving = consecutive >= 3 && now - lastChange < 1.65
        // A supplementary picture can arrive before the very first stream
        // callback. Continue only until a still repeats or the stream resumes.
        let bridging = openingActive && !needsFirst
        guard now - lastLive >= 0.125, attempts < 5,
              moving || bridging || (attempts < 2 && (needsFirst || refresh)),
              now - (recent.last ?? -.infinity) >= 0.125 else { return nil }
        recent.removeAll { now - $0 >= 6 }
        guard recent.count < 8 else { return nil }
        recent.append(now)
        attempts += 1
        return generation
    }
}

private final class ReadingStream: NSObject, SCStreamOutput {
    struct Sample {
        let id = UUID()
        let bytes: Data
        var headers: [Data]? = nil
        let time: Double
    }
    let id: String
    let bounds: CGRect
    // Preview metadata is sampled independently of input hit-testing.
    @MainActor private var metadata: (time: Double, bounds: CGRect, title: String)?
    @MainActor func windowMetadata(_ read: () throws -> (CGRect, String)) rethrows -> (CGRect, String) {
        let now = ProcessInfo.processInfo.systemUptime
        if let metadata, now - metadata.time < 0.1 {
            return (metadata.bounds, metadata.title)
        }
        let (bounds, title) = try read()
        metadata = (now, bounds, title)
        return (bounds, title)
    }
    let title: String
    let quality = PeerCapture.quality
    let weakDirect = PeerCapture.weakDirect
    let paceVideo = PeerCapture.paceVideo
    let prioritizeFrames = PeerCapture.prioritizeFrames
    let compactVideo = PeerCapture.compactVideo
    let mediaTrack = PeerCapture.mediaTrack
    let relayed = PeerCapture.relayBitrate != nil
    private var pictureGate = VideoPictureGate()
    private let idleDirect: Bool
    let detailed = PeerCapture.detailed
    let video: Bool
    func matches(_ id: String, video: Bool) -> Bool {
        self.id == id && self.video == video && detailed == PeerCapture.detailed &&
        relayed == (PeerCapture.relayBitrate != nil) && mediaTrack == PeerCapture.mediaTrack &&
        weakDirect == PeerCapture.weakDirect && prioritizeFrames == PeerCapture.prioritizeFrames && paceVideo == PeerCapture.paceVideo &&
        compactVideo == PeerCapture.compactVideo && quality == PeerCapture.quality
    }
    private let codec: VTCompressionSession?
    private let stream: SCStream
    private let captureQueue = DispatchQueue(label:"Sharkode.reading.frames", qos:.userInitiated)
    private let sourceFilter: SCContentFilter
    private let captureConfig: SCStreamConfiguration
    @MainActor private var activating: Task<Void, Never>?
    @MainActor private var stillRequest: Task<Void, Never>?
    @MainActor private var takingPicture = false
    private var recoveryState = VideoGapRecovery() // captureQueue only
    private var activation: AsyncThrowingStream<Void, Error>.Continuation? // lock
    @MainActor private(set) var activationError: Error?
    private var openingCancelled = false // lock
    private var firstStillPTS: Double? // captureQueue only
    private lazy var context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let lock = NSLock()
    private var history: [Sample] = []
    private var historyBytes=0
    private var needsIndependentFrame=false
    private var oversizedUnit=false
    private let historyLimit:Int
    private var listeners=[UUID:AsyncStream<Void>.Continuation]()
    private var joiners=[UUID:AsyncStream<Void>.Continuation]()
    private let targetFPS: Int32
    private var lastVideoPTS = -Double.infinity
    private var hostOffset: Double?
    private var lastSubmitted = -Double.infinity // accessed only on the sample handler queue

    private var refreshRequested=false
    private var lastKeyframe = -Double.infinity
    private var appliedRate: Int?
    private var directBudget = DirectVideoBudget()

    init(id: String, filter: SCContentFilter, bounds: CGRect, title: String, video: Bool) throws {
        self.video = video
        self.id = id
        self.bounds = bounds
        self.title = title
        // WindowServer bounds use a top-left origin. Match the display by the
        // largest overlap, including windows straddling two monitors.
        let displays = NSScreen.screens.compactMap { screen -> (CGFloat, Int)? in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let overlap = CGDisplayBounds(id.uint32Value).intersection(bounds)
            guard !overlap.isNull else { return nil }
            return (overlap.width * overlap.height, screen.maximumFramesPerSecond)
        }
        let compactVideo = PeerCapture.compactVideo
        // A direct viewer may ask for fewer pixels without lowering capture cadence.
        let fast = video && PeerCapture.prioritizeFrames
        let weakDirect = PeerCapture.weakDirect
        let fps = weakDirect ? 30 : fast ? 60 : compactVideo ? (PeerCapture.paceVideo ? 30 : 45) : min(120, max(60, displays.max(by: { $0.0 < $1.0 })?.1 ?? 60))
        targetFPS = Int32(fps)
        let config = SCStreamConfiguration()
        let mode = PeerCapture.quality
        historyLimit=CaptureFrameBudget.history(video:video,mediaTrack:PeerCapture.mediaTrack,
            highQuality:mode == .original || mode == .hd,detailed:PeerCapture.detailed)
        let edge:CGFloat = weakDirect ? 960 : fast ? (compactVideo ? 960 : 1280) : mode == .original ? CGFloat(WindowVideoSample.maxEdge) : mode == .hd ? 2560 : compactVideo ? 1280 : PeerCapture.detailed ? 2560 : 1920
        let scale = min(CGFloat(filter.pointPixelScale), (video ? edge : 1200) / max(bounds.width, bounds.height))
        config.width = max(2, Int(bounds.width * scale) / 2 * 2)
        config.height = max(2, Int(bounds.height * scale) / 2 * 2)
        config.ignoreShadowsSingleWindow = true
        config.ignoreGlobalClipSingleWindow = true
        config.minimumFrameInterval = CMTime(value: 1, timescale: video ? targetFPS : 24)
        config.pixelFormat = video ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_32BGRA
        // Keep SDR conversion stable when WindowServer adds/removes the opaque panels.
        let displayVideo = video && (id == "$main-display" || id.hasPrefix("$display-"))
        if displayVideo {
            config.colorSpaceName = CGColorSpace.sRGB
            config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        }
        config.queueDepth = video ? 5 : 3
        if video {
            // Deduplicate only ordinary automatic direct video. Other modes
            // have independent limits, especially manual original quality.
            let allowIdle = PeerCapture.mediaTrack && PeerCapture.relayBitrate == nil &&
                mode == .auto && !compactVideo && !fast && !PeerCapture.detailed
            var capped = false
            func makeEncoder(lowLatency: Bool) -> VTCompressionSession? {
                var session: VTCompressionSession?
                let options = lowLatency ? [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary : nil
                let status = VTCompressionSessionCreate(allocator: nil, width: Int32(config.width), height: Int32(config.height),
                    codecType: kCMVideoCodecType_H264, encoderSpecification: options, imageBufferAttributes: nil,
                    compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session)
                guard status == noErr, let session else { return nil }
                if displayVideo {
                    VTSessionSetProperty(session, key:kVTCompressionPropertyKey_YCbCrMatrix, value:kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2)
                }
                var properties: [CFString: Any] = [kVTCompressionPropertyKey_RealTime: true, kVTCompressionPropertyKey_AllowFrameReordering: false,
                    kVTCompressionPropertyKey_ProfileLevel: lowLatency && !PeerCapture.mediaTrack ? kVTProfileLevel_H264_ConstrainedHigh_AutoLevel : kVTProfileLevel_H264_Main_AutoLevel,
                    kVTCompressionPropertyKey_ExpectedFrameRate: fps, kVTCompressionPropertyKey_AverageBitRate: weakDirect ? 950_000 : fast ? (compactVideo ? 2_200_000 : 3_500_000) : mode == .original ? 16_000_000 : mode == .hd ? 8_000_000 : compactVideo ? 1_650_000 : PeerCapture.detailed ? 8_000_000 : 4_000_000]
                if compactVideo && !fast { properties[kVTCompressionPropertyKey_DataRateLimits] = [weakDirect ? 190_000 : 300_000,1] }
                guard VTSessionSetProperties(session, propertyDictionary: properties as CFDictionary) == noErr else {
                    VTCompressionSessionInvalidate(session)
                    return nil
                }
                // Without a short rate window the encoder can spend all the
                // idle credit in the first scroll. Keep the real capture PTS.
                if allowIdle, let rate = properties[kVTCompressionPropertyKey_AverageBitRate] as? Int {
                    let limits = [VideoPictureGate.burstBytes(rate), 1] as CFArray
                    capped = VTSessionSetProperty(session,key:kVTCompressionPropertyKey_DataRateLimits,value:limits) == noErr
                }
                guard VTCompressionSessionPrepareToEncodeFrames(session) == noErr else {
                    VTCompressionSessionInvalidate(session)
                    return nil
                }
                return session
            }
            guard let session = makeEncoder(lowLatency: false) ?? makeEncoder(lowLatency: true) else { throw LinkError("视频编码器未就绪。") }
            codec = session
            idleDirect = capped
        } else { codec = nil; idleDirect = false }
        sourceFilter = filter
        captureConfig = config
        stream = SCStream(filter: filter, configuration: config, delegate: nil)
        super.init()
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue:captureQueue)
    }

    deinit { if let codec { VTCompressionSessionInvalidate(codec) } }

    @MainActor func expired(after time:Double) -> Bool {
        hasVideo && ProcessInfo.processInfo.systemUptime - time > (activating == nil ? 2 : 6)
    }

    @MainActor func cancelOpening() {
        let signal = lock.withLock {
            openingCancelled = true
            defer { activation = nil }
            return activation
        }
        stillRequest?.cancel()
        activating?.cancel()
        signal?.finish(throwing:CancellationError())
    }

    // ScreenCaptureKit can take seconds to activate under pressure. Race its
    // completion against a bounded sequence of pictures of the exact same source.
    // No second video stream, no reuse across selections or curtain revisions.
    @MainActor func start() async throws {
        try Task.checkCancellation()
        guard video, mediaTrack, !relayed else { try await stream.startCapture(); return }
        let (ready, signal) = AsyncThrowingStream<Void, Error>.makeStream()
        try lock.withLock {
            guard !openingCancelled else { throw CancellationError() }
            activation = signal
        }
        activating = Task { [weak self, stream] in
            defer {
                self?.stillRequest?.cancel()
                self?.stillRequest = nil
                self?.activating = nil
            }
            do {
                try Task.checkCancellation()
                try await stream.startCapture()
                signal.finish()
            } catch {
                self?.activationError = error
                signal.finish(throwing:error)
            }
        }
        stillRequest = Task { [weak self] in
            do {
                try await Task.sleep(for:.milliseconds(350))
                // A single still leaves controls frozen on a slow launch.
                // Serialize samples, stop at the first live frame and bound
                // both their number and the time spent on them.
                let deadline = ContinuousClock.now + .seconds(5)
                for n in 0..<20 {
                    guard ContinuousClock.now < deadline else { return }
                    guard let self, self.activating != nil else { return }
                    if n == 0 && self.hasVideo { return }
                    switch try await self.requestPicture() {
                    case .finished: return
                    // Expired requests already spent at least 500 ms in
                    // flight. Don't add a second delay to the next retry.
                    case .expired: continue
                    case .submitted: try await Task.sleep(for:.milliseconds(210))
                    }
                }
            } catch { /* The live capture is authoritative. */ }
        }
        defer { lock.withLock { activation = nil } }
        for try await _ in ready {}
        try Task.checkCancellation()
        guard !lock.withLock({ openingCancelled }) else { throw CancellationError() }
        if let activationError { throw activationError }
    }

    private enum OpeningPicture { case finished, expired, submitted }

    // Never make video reads (or a new selection) wait for a still request.
    // The same capture queue validates the generation before and after capture.
    @MainActor private func repairSilence() {
        guard !Task.isCancelled, activating == nil, stillRequest == nil, !takingPicture,
              activationError == nil, !lock.withLock({ openingCancelled }) else { return }
        stillRequest = Task { [weak self] in
            guard let self else { return }
            defer { self.stillRequest = nil }
            let token: UInt64? = await withCheckedContinuation { result in
                self.captureQueue.async(execute: DispatchWorkItem {
                    let state = self.lock.withLock {
                        (cancelled: self.openingCancelled, needsFirst: self.history.isEmpty, refresh: self.refreshRequested)
                    }
                    let reservation = state.cancelled ? nil : self.recoveryState.reserve(
                        at: ProcessInfo.processInfo.systemUptime, needsFirst: state.needsFirst, refresh: state.refresh)
                    result.resume(returning: reservation)
                })
            }
            guard let token, !Task.isCancelled else { return }
            _ = try? await self.requestPicture(recovery: token)
        }
    }

    @MainActor private func requestPicture(recovery: UInt64? = nil) async throws -> OpeningPicture {
        try Task.checkCancellation()
        guard !takingPicture, !lock.withLock({ openingCancelled }) else { return .finished }
        takingPicture = true
        defer { takingPicture = false }
        let requested = ProcessInfo.processInfo.systemUptime
        #if SHARKODE_VIDEO_PROBE
        if recovery != nil { print("gapRequest", requested) }
        #endif
        let image = try await SCScreenshotManager.captureSampleBuffer(
            contentFilter:sourceFilter, configuration:captureConfig)
        guard !Task.isCancelled, image.isValid, let pixels = image.imageBuffer,
              recovery != nil || activating != nil,
              CVPixelBufferGetWidth(pixels) == captureConfig.width,
              CVPixelBufferGetHeight(pixels) == captureConfig.height,
              CVPixelBufferGetPixelFormatType(pixels) == captureConfig.pixelFormat,
              image.presentationTimeStamp.isNumeric else { return .finished }
        // Queue confinement gives the first live sample priority, even when a
        // still was already in flight. Never feed older pixels to the encoder.
        return await withCheckedContinuation { result in
            captureQueue.async(execute: DispatchWorkItem { [weak self] in
                guard let self, !self.lock.withLock({ self.openingCancelled }),
                      recovery != nil || !self.lastSubmitted.isFinite || self.firstStillPTS != nil,
                      image.presentationTimeStamp.seconds > self.lastVideoPTS else {
                    result.resume(returning:.finished)
                    return
                }
                // An expired screenshot does not make subsequent screenshots
                // unusable. Discard the pixels and allow the next bounded try.
                if ProcessInfo.processInfo.systemUptime - requested >= (recovery == nil ? 0.5 : 0.25) {
                    #if SHARKODE_VIDEO_PROBE
                    print("stale opening picture omitted")
                    #endif
                    result.resume(returning:.expired)
                    return
                }
                if let recovery {
                    guard self.recoveryState.generation == recovery else {
                        result.resume(returning:.finished)
                        return
                    }
                    if self.pictureGate.unchangedDuringGap(pixels, automatic:self.idleDirect),
                       !self.lock.withLock({ self.refreshRequested || self.history.isEmpty }) {
                        self.recoveryState.quiet()
                        result.resume(returning:.finished)
                        return
                    }
                    #if SHARKODE_VIDEO_PROBE
                    print("gapPicture", requested, ProcessInfo.processInfo.systemUptime)
                    #endif
                }
                self.firstStillPTS = image.presentationTimeStamp.seconds
                self.recoveryState.supplemental()
                self.consume(image, pixels)
                result.resume(returning:.submitted)
            })
        }
    }

    @MainActor func stop() async {
        cancelOpening()
        await activating?.value
        try? stream.removeStreamOutput(self, type: .screen)
        try? await stream.stopCapture()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        #if SHARKODE_VIDEO_PROBE
        let callbackTime = ProcessInfo.processInfo.systemUptime
        var complete = false
        defer { print("scCallback", callbackTime, complete ? 1 : 0) }
        #endif
        guard type == .screen, sample.isValid, let buffer = sample.imageBuffer,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              info[.status] as? Int == SCFrameStatus.complete.rawValue else { return }
        #if SHARKODE_VIDEO_PROBE
        complete = true
        #endif
        if let firstStillPTS {
            // A queued sample from before the still must never replace it.
            guard sample.presentationTimeStamp.isNumeric,
                  sample.presentationTimeStamp.seconds > firstStillPTS else { return }
            self.firstStillPTS = nil
            if !idleDirect { pictureGate = VideoPictureGate() }
            // The first live picture must be independently decodable even
            // when its pixels match the opening still and the viewer missed it.
            lock.withLock { refreshRequested = true }
        }
        if mediaTrack && video && !relayed {
            recoveryState.live(at: ProcessInfo.processInfo.systemUptime)
        }
        consume(sample, buffer)
    }

    private func consume(_ sample: CMSampleBuffer, _ buffer: CVPixelBuffer) {
        let now = ProcessInfo.processInfo.systemUptime
        if let codec {
            // A nominal 60 Hz display can deliver just before the 1/60 boundary.
            // Sample with headroom, then cap by capture PTS (not callback arrival).
            let pts=sample.presentationTimeStamp.seconds
            let captured:Double
            if pts.isFinite {
                if pts>lastVideoPTS && pts-lastVideoPTS < 0.75/Double(targetFPS) { return }
                if hostOffset == nil || pts < lastVideoPTS || abs(pts + (hostOffset ?? 0) - now)>0.5 { hostOffset=now-pts }
                captured=min(now,pts+(hostOffset ?? 0));lastVideoPTS=pts
            } else { captured=now }
            let refresh = lock.withLock {
                guard refreshRequested, now-lastKeyframe >= 0.12 else {return false}
                refreshRequested=false
                return true
            }
            if (idleDirect || relayed) && !pictureGate.accepts(buffer, now:now, refresh:refresh, direct:idleDirect) {
                #if SHARKODE_VIDEO_PROBE
                print("scDuplicate", now)
                #endif
                return
            }
            // An idle renewal can use a P-frame. Restore the active GOP as
            // soon as even one visible pixel changes, including chroma.
            let heartbeat = idleDirect && pictureGate.repeated
            if mediaTrack && !relayed && firstStillPTS == nil && !heartbeat {
                recoveryState.changed(at: now)
            }
            let needsKeyframe = (prioritizeFrames && compactVideo && now-lastKeyframe >= 0.20) || VideoPictureGate.needsKeyframe(
                economy: heartbeat || (relayed && compactVideo && quality == .auto),
                gap: now - lastSubmitted, age: now - lastKeyframe, refresh: refresh)
            if needsKeyframe { lastKeyframe = now }
            lastSubmitted = now
            let options = needsKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
            #if SHARKODE_VIDEO_PROBE
            print("scSubmit", captured, now)
            #endif
            VTCompressionSessionEncodeFrame(codec, imageBuffer: buffer, presentationTimeStamp: sample.presentationTimeStamp,
                duration: CMTime(value: 1, timescale: targetFPS), frameProperties: options, infoFlagsOut: nil) { [weak self] status, _, output in
                guard status == noErr, let output, let block = output.dataBuffer,
                      let bytes = try? block.dataBytes(), !bytes.isEmpty, let format = output.formatDescription else { return }
                let sync = (CMSampleBufferGetSampleAttachmentsArray(output, createIfNecessary: false) as? [[String: Any]])?.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool != true
                var headers: [Data]?
                if sync {
                    var sets: [Data] = []
                    for index in 0..<2 {
                        var pointer: UnsafePointer<UInt8>?
                        var size = 0
                        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                            parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let pointer else { return }
                        sets.append(Data(bytes: pointer, count: size))
                    }
                    headers = sets
                }
                #if SHARKODE_VIDEO_PROBE
                print("encoded", captured, ProcessInfo.processInfo.systemUptime)
                #endif
                self?.append(Sample(bytes: bytes, headers: headers, time: captured))
            }
            return
        }
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        guard let jpeg = context.jpegRepresentation(of: CIImage(cvPixelBuffer: buffer), colorSpace: colorSpace,
                                                     options: [quality: 0.5]), jpeg.count <= 480_000 else { return }
        append(Sample(bytes: jpeg, time: now))
    }

    private func append(_ sample: Sample) {
        var firstPicture: AsyncThrowingStream<Void, Error>.Continuation?
        let pending=lock.withLock { () -> [AsyncStream<Void>.Continuation] in
            if video {
                let headerBytes=sample.headers?.reduce(0){$0+4+$1.count} ?? 0
                if sample.bytes.count+headerBytes>CaptureFrameBudget.maxUnit {
                    // A P-frame after a rejected access unit is not decodable.
                    needsIndependentFrame=true
                    oversizedUnit=true
                    refreshRequested=true
                    history.removeAll(keepingCapacity:true);historyBytes=0
                    return []
                }
                if needsIndependentFrame && sample.headers == nil {return []}
                needsIndependentFrame=false
            }
            historyBytes += sample.bytes.count
            history.append(sample)
            // Retain a complete GOP for ordered relay batches, including a missed poll.
            let capacity = relayed && compactVideo && quality == .auto ? Int(targetFPS) * 2 : max(48, Int(targetFPS) * 3 / 4)
            while history.count > (video ? capacity : 6) || historyBytes > historyLimit { historyBytes -= history.removeFirst().bytes.count }
            // A real frame can precede the SCStream start callback. Only a
            // complete, accepted IDR may release the opener early. A stale
            // still, a P-frame or an oversized frame cannot race the callback.
            if sample.headers != nil, !openingCancelled, let signal = activation {
                firstPicture = signal
                activation = nil
            }
            var pending=Array(listeners.values)
            listeners.removeAll()
            if sample.headers != nil && !joiners.isEmpty {
                pending.append(contentsOf:joiners.values)
                joiners.removeAll()
            }
            return pending
        }
        firstPicture?.finish()
        for c in pending { c.finish() }
    }

    // A viewer awaiting an opening repair already waited for a picture.
    // Hand the unchanged state back immediately if feedback can use it.
    // A fresh buffer always wins, and the next normal read still sleeps.
    func emptyBufferWait(after time: Double) -> Duration? {
        if mediaTrack, video, !relayed, PeerCapture.refreshVideo, time > 0,
           ProcessInfo.processInfo.systemUptime - time >= 0.12 {
            return nil
        }
        return .milliseconds(140)
    }

    func nextSamples(after time:Double) async -> [Sample] {
        var budget = compactVideo ? PeerCapture.relayBitrate : nil
        let oversized=lock.withLock {let was=oversizedUnit;oversizedUnit=false;return was}
        if (mediaTrack && !detailed) || quality == .original || quality == .hd {
            let target:Int? = quality == .original ? 16_000_000 : quality == .hd ? 8_000_000 : nil
            budget = directBudget.rate(compact:compactVideo, refresh:PeerCapture.refreshVideo || oversized,
                                       now:ProcessInfo.processInfo.systemUptime,manualRate:target,oversized:oversized,weak:weakDirect)
        }
        if let codec, let rate = budget, appliedRate != rate {
            if VTSessionSetProperty(codec,key:kVTCompressionPropertyKey_AverageBitRate,value:NSNumber(value:rate)) == noErr {
                appliedRate = rate
                let limits = [idleDirect ? VideoPictureGate.burstBytes(rate) : rate/5, 1] as CFArray
                VTSessionSetProperty(codec,key:kVTCompressionPropertyKey_DataRateLimits,value:limits)
            }
        }
        if PeerCapture.refreshVideo { lock.withLock { refreshRequested=true } }
        let existing=samples(after:time)
        // Joining a moving, already encoded window can otherwise send up to
        // a GOP of history in one burst. Prefer a fresh, independent picture
        // within two or three capture ticks. Keep the complete chain if the
        // desktop went quiet. Never drop a reference from a running viewer.
        if mediaTrack, video, !relayed, time == 0, let first=existing.first,
           let last=existing.last, last.time-first.time >= 0.15,
           (ProcessInfo.processInfo.systemUptime-last.time < 0.06 ||
            ProcessInfo.processInfo.systemUptime-first.time > 0.45) {
            return await joinMovingWindow(after:last.time)
        }
        if !existing.isEmpty {return existing}
        guard let wait = emptyBufferWait(after: time) else {return []}
        let id=UUID(), (events,signal)=AsyncStream<Void>.makeStream()
        lock.withLock {listeners[id]=signal}
        defer {_ = lock.withLock {listeners.removeValue(forKey:id)};signal.finish()}
        let raced=samples(after:time)
        if !raced.isEmpty {return raced}
        let deadline=Task {do {try await Task.sleep(for:wait);signal.finish()} catch {}}
        defer {deadline.cancel()}
        for await _ in events {}
        if Task.isCancelled { return [] }
        let result = samples(after:time)
        if result.isEmpty && video && mediaTrack && !relayed { await repairSilence() }
        return result
    }

    private func joinMovingWindow(after cursor:Double) async -> [Sample] {
        let id=UUID(), (events,signal)=AsyncStream<Void>.makeStream()
        let shouldWait=lock.withLock {
            guard !history.contains(where:{$0.time>cursor && $0.headers != nil}) else {return false}
            joiners[id]=signal
            refreshRequested=true
            return true
        }
        if shouldWait {
            defer {_ = lock.withLock {joiners.removeValue(forKey:id)};signal.finish()}
            let timeout=Task {
                do {try await Task.sleep(for:.milliseconds(45));signal.finish()} catch {}
            }
            defer {timeout.cancel()}
            for await _ in events {}
        }
        return Task.isCancelled ? [] : samples(after:0)
    }

    var hasVideo: Bool { lock.withLock { history.contains { $0.headers != nil } } }

    func samples(after time: Double) -> [Sample] {
        let threshold = max(time, ProcessInfo.processInfo.systemUptime - (video ? 0.65 : 0.3))
        return lock.withLock {
            guard let first = history.firstIndex(where: { $0.time > threshold }) else { return [] }
            guard video else { return Array(history[first...]) }
            if let latestKey = history[first...].lastIndex(where: { $0.headers != nil }) {
                return Array(history[latestKey...])
            }
            // The ordered RTP producer already sent the preceding samples. Keep
            // references for the pull/relay clients that reconstruct each batch.
            if mediaTrack, first > 0, history[first-1].time == time {
                return Array(history[first...])
            }
            // Each reply starts at a keyframe so loss or skipped replies never break decoding.
            guard let start = history[...first].lastIndex(where: { $0.headers != nil }) ??
                    history[first...].firstIndex(where: { $0.headers != nil }) else { return [] }
            return Array(history[start...])
        }
    }
}

extension MacDesktop {
    // Check only the editor's nearby controls; conversation history may mention the same filename.
    func attachmentChip(_ name: String, window: String, title: String? = nil, remove: Bool = false) -> Bool {
        let frame = context()
        guard let id = frame.window, window == "\(frame.pid)/\(id)", title.map({ $0.isEmpty || info(id)?[kCGWindowName as String] as? String == $0 }) ?? true, var editor = field(frame.pid) else {return false}
        for _ in 0..<3 {
            guard let parent = attribute(editor,kAXParentAttribute),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else {break}
            editor = parent as! AXUIElement
            let role = attribute(editor,kAXRoleAttribute) as? String
            if role == "AXWebArea" || role == kAXWindowRole {break}
            var pending = [editor], visited = 0
            while let node = pending.popLast(), visited < 50 {
                visited += 1
                let description = [kAXTitleAttribute,kAXDescriptionAttribute,kAXHelpAttribute].compactMap {attribute(node,$0) as? String}
                if remove, attribute(node,kAXRoleAttribute) as? String == kAXButtonRole,
                   description.contains(where: { ["Remove "+name,"Remove attachment "+name,"移除"+name,"移除 "+name,"删除附件 "+name].contains($0) }),context().window == id {
                    return AXUIElementPerformAction(node,kAXPressAction as CFString) == .success
                }
                if !remove, description.contains(where: { value in
                    value.contains(name) && ["remove","attachment","移除","附件"].contains(where:value.lowercased().contains)
                }) {return true}
                pending.append(contentsOf:(attribute(node,kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(32))
            }
        }
        return false
    }
    private func attachmentEditor(_ frame: FrameContext) -> AXUIElement? {
        func composer(_ element: AXUIElement) -> Bool {
            if chatEditor(element) || isCodeComposer(element) {return true}
            guard [kAXTextAreaRole,kAXTextFieldRole].contains(attribute(element,kAXRoleAttribute) as? String ?? ""),
                  attribute(element,kAXSubroleAttribute) as? String != "AXSecureTextField",
                  attribute(element,kAXEnabledAttribute) as? Bool != false else {return false}
            let hint=[kAXDescriptionAttribute,kAXPlaceholderValueAttribute,"AXDOMIdentifier"].compactMap {attribute(element,$0) as? String}.joined(separator:" ").lowercased()
            return ["message chatgpt","ask cursor","work with codex","chat-input","chatinput","prompt-textarea","发送消息","输入消息"].contains(where:hint.contains)
        }
        if let focused=field(frame.pid), let role=attribute(focused,kAXRoleAttribute) as? String,
           [kAXTextAreaRole,kAXTextFieldRole].contains(role),
           attribute(focused,kAXSubroleAttribute) as? String != "AXSecureTextField",
           attribute(focused,kAXEnabledAttribute) as? Bool != false {return focused}
        let app=AXUIElementCreateApplication(frame.pid)
        AXUIElementSetMessagingTimeout(app,0.15)
        guard let win=attribute(app,kAXFocusedWindowAttribute),CFGetTypeID(win)==AXUIElementGetTypeID() else {return nil}
        let root=win as! AXUIElement
        guard number(root)==frame.window else{return nil}
        var stack=[root], candidate:AXUIElement?,visited=0
        let deadline=ProcessInfo.processInfo.systemUptime+0.25
        while let node=stack.popLast() {
            visited+=1
            guard visited<=400,ProcessInfo.processInfo.systemUptime<deadline else{return nil}
            if composer(node){guard candidate==nil else{return nil};candidate=node}
            else{stack.append(contentsOf:attribute(node,kAXChildrenAttribute) as? [AXUIElement] ?? [])}
        }
        guard let candidate,context().window==frame.window,
              AXUIElementSetAttributeValue(candidate,kAXFocusedAttribute as CFString,kCFBooleanTrue) == .success,
              let focused=field(frame.pid),CFEqual(focused,candidate) else{return nil}
        return focused
    }
    func pasteAttachment(_ url: URL, window: String, title: String? = nil) -> String {
        let frame = context()
        guard let id = frame.window, window == "\(frame.pid)/\(id)",
              title.map({ $0.isEmpty || info(id)?[kCGWindowName as String] as? String == $0 }) ?? true,
              let editor = attachmentEditor(frame) else {return "savedOnly"}
        let alreadyPresent = attachmentChip(url.lastPathComponent,window:window,title:title)
        let board = NSPasteboard.general
        board.clearContents()
        guard board.writeObjects([url as NSURL]), context().window == id,
              let focused = field(frame.pid), CFEqual(editor,focused) else {return "savedOnly"}
        do {try key(9,flags:.maskCommand,pid:frame.pid);return alreadyPresent ? "inspectOnly" : "inspect"}
        catch {return "savedOnly"}
    }
}
