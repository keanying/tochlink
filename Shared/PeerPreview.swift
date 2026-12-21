import Foundation
#if canImport(SharkPeer)
import SharkPeer
import ImageIO
import Network

private func background<T>(_ op: @escaping () throws -> T) async throws -> T {
    try await Task.detached(priority:.userInitiated) { try op() }.value
}

extension Request {
    var isDirectRead:Bool { if case .windows=self {return true}; return false }
    var directAllowed:Bool {
        switch self {
        case .windows, .clipboard: return true
        case .attachment(let file): return file.operation=="write"
        case .control(let action): if case .type=action.gesture {return true};return false
        default:return false
        }
    }
}

private struct DirectRequest:Codable {
    let rpc:Request
    var companion:Bool?=nil
    var permitted:Bool {
        guard companion == true else {return rpc.directAllowed}
        guard case .window(let id)=rpc else{return false}
        return !id.isEmpty && id != "desktop" && !id.hasPrefix("$")
    }
}
@MainActor enum DirectRequests {
    static var routes=[UUID:(PeerLink,Pairing,Bool)]()
    static func exchange(_ request:Request,pairing:Pairing,device:UUID,companion:Bool=false) async throws -> Snapshot? {
        let call=DirectRequest(rpc:request,companion:companion ? true:nil)
        guard call.permitted, let (link,bound,supported)=routes[device], !companion || supported, bound.secret==pairing.secret,
              bound.serviceHost==pairing.serviceHost, bound.port==pairing.port else {return nil}
        let payload=try JSONEncoder().encode(call)
        try Task.checkCancellation()
        let reply:Reply
        do {
            let data=try await background {try link.exchange(payload,ms:request.isDirectRead || companion ? 1800 : 10000)}
            reply=try JSONDecoder().decode(Reply.self,from:data)
        } catch {
            if routes[device]?.0 === link { routes.removeValue(forKey:device) }
            if case .control=request {throw VoiceReceiptMissing()}
            try Task.checkCancellation()
            return nil
        }
        switch reply {
        case .state(let value):return value
        case .rejected(let reason):throw RemoteRejection(reason:reason)
        }
    }
}

private struct MediaStart:Codable,Equatable {let mediaWindow:String;var selection:UUID?=nil;var compactVideo:Bool?=nil;var paceVideo:Bool?=nil;var quality:String?=nil;var prioritizeFrames:Bool?=nil;var holdSeconds:Int?=nil}
private struct DeltaRequest:Codable {let req:Request;let after:UUID?;var pointer:DesktopAction?=nil}

private struct InputAck:Codable {let id:UUID; var reason:String?}
@MainActor final class DirectInput {
    static var routes=[UUID:DirectInput]()
    let link:PeerLink
    private var receipts: [Task<Void, Error>] = []
    private var motionWindow = MotionWindow()
    private var usable = true
    private var rejectedDelta: (frame: UUID, error: RemoteRejection)?
    #if SCROLL_PROBE
    var measuredAcks = [Double]()
    #endif

    init(_ link: PeerLink) { self.link = link }

    // The channel is ordered. Only one reader may consume it, including when a
    // click or drag release follows several outstanding scroll deltas.
    private func expectReceipt(_ id: UUID, frame: UUID, continuous: Bool) -> Task<Void, Error> {
        let prior = receipts.last
        let sentAt = ProcessInfo.processInfo.systemUptime
        let task = Task { @MainActor in
            if let prior { _ = await prior.result }
            defer { receipts.removeFirst() }
            guard usable else { throw LinkError("输入连接已断开。") }
            do {
                let data = try await background { try self.link.readInput(3500) }
                let ack = try JSONDecoder().decode(InputAck.self, from: data)
                guard ack.id == id else { throw LinkError("未能确认操作结果。") }
                if continuous {motionWindow.record(ack.reason == nil ? ProcessInfo.processInfo.systemUptime-sentAt : 0)}
                if let reason = ack.reason { throw RemoteRejection(reason: reason) }
                #if SCROLL_PROBE
                measuredAcks.append((ProcessInfo.processInfo.systemUptime - sentAt) * 1000)
                #endif
            } catch let rejection as RemoteRejection {
                if continuous { rejectedDelta = (frame, rejection) }
                throw rejection
            } catch {
                usable = false
                throw error
            }
        }
        receipts.append(task)
        return task
    }

    static func send(_ action: DesktopAction, device: UUID?) async throws -> Bool {
        if case .type = action.gesture { return false }
        guard let device, let route = routes[device], route.usable, route.link.inputReady() else { return false }
        let bytes = try JSONEncoder().encode(action)
        guard bytes.count <= 16384 else { return false }
        let continuous = action.gesture.isContinuousDelta
        if continuous {
            while route.receipts.count >= route.motionWindow.limit, let oldest = route.receipts.first {
                _ = await oldest.result
                try Task.checkCancellation()
                guard routes[device] === route, route.usable else { throw CancellationError() }
            }
        }
        if let rejection = route.rejectedDelta {
            route.rejectedDelta = nil
            if continuous && rejection.frame == action.frame { throw rejection.error }
        }
        do { try route.link.sendInput(bytes) }
        catch { route.usable = false; throw error }
        if action.gesture.isPointerMotion { return true }
        let receipt = route.expectReceipt(action.id, frame: action.frame, continuous: continuous)
        if !continuous { try await receipt.value }
        return true
    }
}

// ScreenCaptureKit may deliver no further complete buffers for a static
// desktop. Retain just the opening independent picture for loss feedback.
// Never issue another frame ID, refresh its input age, or cross a selection.
private struct OpeningPicture {
    let instance:UUID
    let captured:Double
    let metadata:Data
    let avcc:Data
    var attempts=0
    var lastRetry:Double?

    mutating func retryStamp(instance:UUID, now:Double)->Int64? {
        let age=now-captured
        guard self.instance==instance,age>=0.12,age<1.5,attempts<2,
              lastRetry.map({now-$0>=0.35}) ?? true else{return nil}
        attempts+=1
        lastRetry=now
        // A new RTP timestamp keeps a partial previous access unit separate.
        // The authenticated sampledAt in metadata remains unchanged.
        return Int64(captured*90000)+Int64(attempts)
    }
}

@MainActor final class PeerHost {
    private var link: PeerLink?
    private var session: UUID?
    private var acceptingMediaInput=true
    private var deadline = Date.distantPast
    private var pending:(id:UUID,link:PeerLink,expires:Date)?
    // A held transport has no usable media or input lease. A fresh, paired
    // cloud call must present the one-use selection sent over this peer.
    private var parked: (ticket:UUID, until:ContinuousClock.Instant, wake:Task<Void,Never>)?
    private func alive(_ p:PeerLink) -> Bool {
        guard link === p else { return false }
        if let parked { return ContinuousClock.now < parked.until }
        return Date() < deadline
    }
    private func park(_ request:MediaStart, peer p:PeerLink) -> Bool {
        guard parked == nil, link === p, Date() < deadline,
              let ticket=request.selection, ticket != session, ticket != pending?.id,
              let seconds=request.holdSeconds, seconds>0, BackgroundConnection(rawValue:seconds) != nil else {return false}
        acceptingMediaInput=false
        p.setSpeakerAllowed(false)
        deadline = .distantPast
        let until = ContinuousClock.now.advanced(by:.seconds(seconds))
        let wake = Task { @MainActor [weak self] in
            do {try await Task.sleep(until:until,clock:.continuous)} catch {return}
            if self?.link === p, self?.parked?.ticket == ticket {self?.retire()}
        }
        parked=(ticket,until,wake)
        releaseInput()
        pauseVideo()
        return true
    }
    var pauseVideo:@MainActor ()->Void = {}
    var releaseInput:@MainActor ()->Void = {}
    var prepareDisplays: @MainActor () -> Void = {}
    private func retire() {
        guard let old=link else{return}
        parked?.wake.cancel();parked=nil
        link=nil;session=nil;releaseInput()
        Task.detached {old.close()}
    }
    private func dropPending() {
        guard let old=pending else{return}
        pending=nil
        Task.detached {old.link.close()}
    }
    func stop() {dropPending();retire()}
    func candidates(_ id:UUID,_ update:String)->String? {
        let candidate:PeerLink
        if let pending,pending.id==id,Date()<pending.expires {candidate=pending.link}
        else if session==id,Date()<deadline,let link {candidate=link}
        else {return nil}
        do { try candidate.applyBatch(update);return candidate.candidateBatch() } catch {return nil}
    }
    func renew(_ id:UUID)->Bool {
        if pending?.id==id,let slot=pending,Date()<slot.expires {
            pending?.expires=Date().addingTimeInterval(15)
            return true
        }
        if let hold=parked {
            guard id == hold.ticket, ContinuousClock.now < hold.until, link != nil else {return false}
            parked=nil
            hold.wake.cancel()
            deadline=Date().addingTimeInterval(15)
            return true
        }
        guard session == id, Date() < deadline else { return false }
        deadline=Date().addingTimeInterval(15); return true
    }
    func answer(_ id:UUID,_ offer:String,server:String,handle:@escaping @MainActor(Request) async -> Reply) async throws -> String {
        guard id != session,id != pending?.id,id != parked?.ticket,let p=PeerNewAnswerLink("stun:"+server+":443",offer,nil) else { throw LinkError("ICE unavailable") }
        dropPending()
        pending=(id,p,Date().addingTimeInterval(15))
        do {
            let answer=try await background { var err:NSError?; let value=p.answer(offer,error:&err); if let err {throw err}; return value }
            guard pending?.link === p,!Task.isCancelled else {throw CancellationError()}
            // Overlap display discovery with ICE, without waking a screen or
            // capturing anything. A replacement path already has a live host.
            if link == nil { prepareDisplays() }
            Task {
                let ready=await Task.detached {p.ready(11500)}.value
                guard let slot=pending,slot.link === p else{return}
                guard ready,Date()<slot.expires else {dropPending();return}
                retire()
                pending=nil
                link=p;session=id;acceptingMediaInput=true;deadline=slot.expires
                begin(p,handle:handle)
            }
            return answer
        } catch { if pending?.link === p {dropPending()};throw error }
    }
    private func begin(_ p:PeerLink,handle:@escaping @MainActor(Request) async -> Reply) {
            var watchedDisplay="$main-display"
            Task {
                defer { if link === p { retire() } }
                while link === p, Date()<deadline {
                    do {
                        let bytes=try await background {try p.read(12000)}; guard link === p, Date()<deadline else { return }
                        if let start=try? JSONDecoder().decode(MediaStart.self,from:bytes) {
                            guard start.holdSeconds == nil else {return}
                            var requested=start
                            var controlEnded=false
                            // The ordered control channel remains readable while the independent RTP track streams.
                            let changes:Task<Void,Never>? = start.selection == nil ? nil : Task { @MainActor in
                                defer {
                                    controlEnded=true
                                    if link === p && !Task.isCancelled {retire()}
                                }
                                while link === p, !Task.isCancelled {
                                    do {
                                        let data=try await background {try p.read(60_000)}
                                        guard link === p, !Task.isCancelled else{return}
                                        guard Date()<deadline, parked == nil else {return}
                                        if let call=try? JSONDecoder().decode(DirectRequest.self,from:data) {
                                            guard call.permitted else {return}
                                            let answer=await PeerCapture.$companion.withValue(call.companion == true) {await handle(call.rpc)}
                                            guard link === p, Date()<deadline else {return}
                                            try await background {try p.send(JSONEncoder().encode(answer))}
                                            continue
                                        }
                                        guard let next=try? JSONDecoder().decode(MediaStart.self,from:data),next.selection != nil else{return}
                                        if next.holdSeconds != nil {
                                            guard next.mediaWindow==requested.mediaWindow,
                                                  next.selection != requested.selection,
                                                  park(next,peer:p) else {return}
                                        }
                                        acceptingMediaInput=false
                                        requested=next
                                    } catch {
                                        if error.localizedDescription.contains("peer timed out") {continue}
                                        return
                                    }
                                }
                            }
                            defer {changes?.cancel()}
                            var active=start
                            var reduced=false
                            var last=0.0
                            var opening:OpeningPicture?
                            while alive(p), !controlEnded {
                                if requested.holdSeconds != nil {
                                    opening=nil
                                    // A successful lease by itself never starts capture.
                                    if let pause=parked {await pause.wake.value}
                                    else {
                                        try await Task.sleep(for:.milliseconds(50))
                                    }
                                    continue
                                }
                                let weak = (requested.quality == nil || requested.quality == "auto") && requested.paceVideo != true && p.videoCongested()
                                if active != requested || reduced != weak {
                                    active=requested; reduced=weak; last=0; opening=nil
                                }
                                if let first=opening, ProcessInfo.processInfo.systemUptime-first.captured>=1.5 {opening=nil}
                                let refresh = p.takeVideoRefresh()
                                let reply = await PeerCapture.$refreshVideo.withValue(refresh) {
                                    await PeerCapture.$selection.withValue(active.selection) {
                                        await PeerCapture.$compactVideo.withValue(weak || active.compactVideo == true) {
                                            await PeerCapture.$quality.withValue(RemoteQuality(rawValue:active.quality ?? "") ?? .auto) {
                                                await PeerCapture.$paceVideo.withValue(active.paceVideo == true && active.compactVideo == true && PeerCapture.quality == .auto) {
                                                    let fast = !weak && active.prioritizeFrames == true && !PeerCapture.paceVideo &&
                                                        (PeerCapture.quality == .smooth || (PeerCapture.quality == .auto && PeerCapture.compactVideo))
                                                    return await PeerCapture.$prioritizeFrames.withValue(fast) {
                                                        await PeerCapture.$weakDirect.withValue(weak) {
                                                            await PeerCapture.$mediaTrack.withValue(true) { await handle(.videoWindow(active.mediaWindow,last)) }
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                                guard alive(p) else{return}
                                guard active == requested else {continue}
                                if case .rejected("正在刷新画面。")=reply {try await Task.sleep(for:.milliseconds(12));continue}
                                guard case .state(var snapshot)=reply else{p.reportCaptureFailure();return}
                                guard let newest=snapshot.frame else {
                                    guard snapshot.unchanged==true else {p.reportCaptureFailure();return}
                                    if refresh, let stamp=opening?.retryStamp(instance:snapshot.instance,now:ProcessInfo.processInfo.systemUptime),
                                       let first=opening {
                                        try await background {
                                            try p.writeVideo(first.metadata,avcc:first.avcc,stamp:stamp)
                                            #if SHARKODE_VIDEO_PROBE
                                            print("wire",first.captured,ProcessInfo.processInfo.systemUptime)
                                            print("repaired opening",first.attempts)
                                            #endif
                                        }
                                    }
                                    continue
                                }
                                snapshot.videoSelection=active.selection
                                watchedDisplay=active.mediaWindow
                                acceptingMediaInput=true
                                p.setSpeakerAllowed(true)
                                let batch=(snapshot.motionFrames ?? [])+[newest];snapshot.motionFrames=nil
                                for var f in batch {
                                    guard active == requested else {break}
                                    guard let time=f.sampledAt,time>last,let payload=f.avcPayload else{continue}
                                    guard link === p,Date()<deadline else{return}
                                    let isOpening=last==0 && f.avcParameterSets != nil
                                    last=time;f.avcPayload=nil;snapshot.frame=f
                                    let meta=try JSONEncoder().encode(snapshot)
                                    // Put SPS/PPS in-band as well as in the frame metadata for VideoToolbox.
                                    var unit=Data()
                                    for parameter in f.avcParameterSets ?? [] {
                                        var n=UInt32(parameter.count).bigEndian
                                        withUnsafeBytes(of:&n){unit.append(contentsOf:$0)};unit.append(parameter)
                                    }
                                    unit.append(payload)
                                    let avcc=unit
                                    opening=isOpening ? OpeningPicture(instance:snapshot.instance,captured:time,metadata:meta,avcc:avcc) : nil
                                    try await background {
                                        try p.writeVideo(meta,avcc:avcc,stamp:Int64(time*90000))
                                        #if SHARKODE_VIDEO_PROBE
                                        print("wire", time, ProcessInfo.processInfo.systemUptime)
                                        #endif
                                    }
                                    HostVideoPath.record("点对点直连")
                                }
                            }
                            return
                        }
                        let delta=try? JSONDecoder().decode(DeltaRequest.self,from:bytes)
                        let req=try delta?.req ?? JSONDecoder().decode(Request.self,from:bytes)
                        if let action=delta?.pointer,case .pointerMove=action.gesture {_ = await handle(.control(action))}
                        let result:Reply
                        switch req {
                        case .detailedWindow(let window,let cursor): result=await PeerCapture.$detailed.withValue(true) {await handle(.videoWindow(window,cursor))}
                        case .window,.screen,.videoWindow: result=await handle(req)
                        default:return
                        }
                        guard link === p, Date()<deadline else {return}
                        switch req {
                        case .window(let id),.detailedWindow(let id,_),.videoWindow(let id,_): watchedDisplay=id
                        case .screen: watchedDisplay="$main-display"
                        default: break
                        }
                        if case .state(let snapshot)=result {p.setSpeakerAllowed(snapshot.frame != nil || snapshot.unchanged == true)} else {p.setSpeakerAllowed(false)}
                        var wire=result
                        if let delta,case .state(var s)=result,let frames=s.motionFrames,let i=frames.firstIndex(where:{$0.id==delta.after}) {
                            s.motionFrames=Array(frames.dropFirst(i+1));s.deltaVideo=true;wire = .state(s)
                        }
                        let body=try JSONEncoder().encode(wire)
                        try await background { try p.send(body) }
                        if case .state(let state)=wire, state.frame != nil { HostVideoPath.record("点对点直连") }
                    } catch { return }
                }
            }
            Task {
                while alive(p) {
                    guard let data=try? await background({try p.readInput(1500)}) else {return}
                    guard alive(p) else{return}
                    guard parked == nil else {continue}
                    guard let action=try? JSONDecoder().decode(DesktopAction.self,from:data) else{continue}
                    if case .type=action.gesture {continue}
                    let reply:Reply = acceptingMediaInput ? await handle(.control(action)) : .rejected("正在切换窗口，请稍后再试。")
                    if action.gesture.isPointerMotion {continue}
                    var ack=InputAck(id:action.id)
                    if case .rejected(let reason)=reply {ack.reason=reason}
                    guard let raw=try? JSONEncoder().encode(ack) else{return}
                    do {try p.sendInput(raw)} catch {return}
                }
            }
            #if os(macOS)
            Task {
                await SystemAudioCapture.serve(p,alive:{self.alive(p)},watching:{self.parked == nil && self.acceptingMediaInput && HostAccess.granted})
            }
            Task {
                let receiver=SkyReceiver()
                await receiver.run(p,display:{watchedDisplay},valid:{self.alive(p)},watching:{self.parked == nil && self.acceptingMediaInput && HostAccess.granted})
            }
            #endif

    }
}

@MainActor final class PeerPointer {
    static var routes=[UUID:PeerPointer]()
    var item:(DesktopAction,CheckedContinuation<Void,Never>)?
    var flight:CheckedContinuation<Void,Never>?
    static func move(_ action:DesktopAction,device:UUID?) async ->Bool {
        guard let device,let route=routes[device],route.item==nil else{return false}
        await withCheckedContinuation{route.item=(action,$0)}
        return true
    }
    func close(){item?.1.resume();item=nil;flight?.resume();flight=nil}
}
// Gather local candidates while the user chooses a window. The offer is sent
// only after selection, so preparing it cannot replace the active host session.
@MainActor final class WindowPreviewOffer {
    private static var pending:WindowPreviewOffer?
    let device:UUID
    let server:String
    let peer:PeerLink
    private let gathering:Task<Void,Error>
    private let created=ContinuousClock.now
    private let path = RoutedPreview.currentPath
    private let preference = ConnectionPreference.selected

    init(device:UUID,server:String,interface:String,video:Bool,thorough:Bool=false) throws {
        let stun="stun:"+server+":443"
        var scope=interface
        #if os(iOS)
        if scope.isEmpty && !thorough && preference != .tailscale {
            scope=DirectProbe.initialInterface(path:path)
        }
        #endif
        guard let link=PeerNewViewerLink(stun,scope,preference.rawValue,thorough,nil) else {throw LinkError("ICE unavailable")}
        self.device=device
        self.server=server
        peer=link
        gathering=Task.detached(priority:.userInitiated) {
            if video {try link.enableVideoReceiver()}
            try link.prepareOffer()
        }
    }
    // Detached Go calls don't inherit Swift cancellation. Only the task
    // owning a consumed offer may interrupt these waits, never a subscriber
    // to the shared video route or the old peer during a handover.
    private func negotiating<T>(_ wait: () async throws -> T) async throws -> T {
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            let result = try await wait()
            try Task.checkCancellation()
            return result
        }, onCancel: { [peer] in
            Task.detached { peer.close() }
        })
    }
    // The host may advertise incremental exchange after prewarming started.
    // Read the current addresses once, with the confirmed capabilities.
    func localOffer(trickle:Bool) async throws -> String {
        try await negotiating { [peer, gathering] in
            try await gathering.value
            try Task.checkCancellation()
            return try await background {
                if trickle {peer.enableTrickle()}
                var error:NSError?
                let value=peer.offer(&error)
                if let error {throw error}
                return value
            }
        }
    }
    func waitForChannel(_ milliseconds: Int) async throws -> Bool {
        try await negotiating { [peer] in
            try await background { peer.viewerReady(milliseconds) }
        }
    }
    func close() {
        let link=peer
        Task.detached {link.close()}
    }
    static func discard() {
        pending?.close()
        pending=nil
    }
    static func prepare(device:UUID,server:String) {
        if let pending, pending.matches(device,server) {return}
        discard()
        // The monitor starts lazily. An unsatisfied initial snapshot cannot
        // be reused and would launch unrestricted gathering at app startup.
        guard RoutedPreview.currentPath.status == .satisfied else {return}
        guard let prepared=try? WindowPreviewOffer(device:device,server:server,interface:"",video:true) else {return}
        pending=prepared
        Task { [weak prepared] in
            try? await Task.sleep(for:.seconds(10))
            if let prepared, pending === prepared {discard()}
        }
    }
    private func matches(_ device:UUID,_ server:String)->Bool {
        preference == ConnectionPreference.selected && self.device==device && self.server==server && path.status == .satisfied && path == RoutedPreview.currentPath && created.duration(to:.now) < .seconds(10)
    }
    static func take(device:UUID,server:String)->WindowPreviewOffer? {
        guard let pending, pending.matches(device,server) else {discard();return nil}
        self.pending=nil
        return pending
    }
}

// The transport has one reader. Changing the subscriber cannot leave two
// readers racing for the same keyframe.
@MainActor final class WindowVideoRoute {
    private static var current:WindowVideoRoute?
    private let device:UUID?
    private let host:UUID
    private let service:String
    private let secret:Data
    private var worker:Task<Void,Never>?
    private var migration:Task<Void,Never>?
    private var pathCheck:Task<Void,Never>?
    private let pairing:Pairing
    private var receivedAt=ContinuousClock.now
    private var subscriber:AsyncThrowingStream<Snapshot,Error>.Continuation?
    fileprivate private(set) var exceededDeadline=false
    private var firstFrameDeadline:Task<Void,Never>?
    private var idle:Task<Void,Never>?
    private var wake:Task<Void,Never>?
    fileprivate var renewForResume:(@MainActor (UUID) async throws -> Void)?
    private var hold:(ticket:UUID, until:ContinuousClock.Instant)?
    fileprivate var paused:Bool {hold != nil}
    fileprivate private(set) var holdRevision=0

    static func resuming(_ pairing:Pairing)->Bool {
        canReuse(pairing) && current?.paused == true
    }

    static func pause(_ pairing:Pairing, target:String, for option:BackgroundConnection) {
        guard let route=current, canReuse(pairing), route.request.mediaWindow==target,
              option != .disconnect, route.renewForResume != nil, route.migration==nil,
              route.firstFrameDeadline==nil, let peer=route.peer else { discard(); return }
        guard !route.paused else {return}
        route.pathCheck?.cancel()
        route.idle?.cancel()
        let ticket=UUID()
        let until=ContinuousClock.now.advanced(by:.seconds(option.rawValue))
        route.holdRevision &+= 1
        route.hold=(ticket,until)
        route.subscriber?.finish(throwing:CancellationError())
        route.subscriber=nil
        route.request=MediaStart(mediaWindow:target,selection:ticket,holdSeconds:option.rawValue)
        do {try peer.send(JSONEncoder().encode(route.request))} catch {route.stop(error);return}
        route.idle=Task { @MainActor [weak route] in
            do {try await Task.sleep(until:until,clock:.continuous)} catch {return}
            if route?.hold?.ticket==ticket {route?.stop()}
        }
    }

    // Never resume from a cached frame or the old input lease. Obtain a new
    // grant for this one paused link before selecting a fresh keyframe.
    private func switchVideo(_ peer:PeerLink) {
        guard let hold, let renewForResume else {
            do {try peer.send(JSONEncoder().encode(request))} catch {stop(error)}
            return
        }
        guard ContinuousClock.now < hold.until else {stop(URLError(.timedOut));return}
        guard wake == nil else {return}
        wake=Task { @MainActor [weak self] in
            do {
                try await renewForResume(hold.ticket)
                guard let self, !Task.isCancelled, self.peer === peer, self.hold?.ticket==hold.ticket else {return}
                guard ContinuousClock.now < hold.until else {throw URLError(.timedOut)}
                self.wake=nil
                self.hold=nil
                self.selectedAt = .now
                self.armDeadline(Self.selectionBudget)
                try peer.send(JSONEncoder().encode(self.request))
            } catch {if !Task.isCancelled {self?.stop(error)}}
        }
    }
    fileprivate var request:MediaStart
    fileprivate weak var backup:RoutedPreview.Backup?
    fileprivate var peer:PeerLink?
    // Windows can take 2 s to enter backup capture. Allow encoding and
    // transport after that, including a renewed background lease.
    fileprivate static var selectionBudget:Duration { RoutedPreview.metered ? .seconds(5) : .seconds(4) }
    fileprivate var selectedAt=ContinuousClock.now

    private init(_ pairing:Pairing,host:UUID,target:String) {
        self.pairing=pairing;device=pairing.device; service=pairing.serviceHost; secret=pairing.secret; self.host=host
        request=MediaStart(mediaWindow:target,selection:UUID())
    }
    static func discard() { current?.stop(CancellationError()) }
    static func canReuse(_ pairing:Pairing)->Bool {
        guard let current else{return false}
        if let hold=current.hold, ContinuousClock.now >= hold.until { current.stop(); return false }
        return current.peer != nil && current.device==pairing.device && current.service==pairing.serviceHost && current.secret==pairing.secret
    }
    fileprivate static func frames(_ pairing:Pairing,host:UUID,target:String,backup:RoutedPreview.Backup,retry:Int)->AsyncThrowingStream<Snapshot,Error> {
        let route:WindowVideoRoute
        if let active=current, active.device==pairing.device, active.host==host,
           active.service==pairing.serviceHost, active.secret==pairing.secret {
            route=active
        } else {
            current?.stop()
            route=WindowVideoRoute(pairing,host:host,target:target)
            current=route
        }
        route.backup=backup
        if !route.paused {route.idle?.cancel()}
        route.subscriber?.finish(throwing:CancellationError())
        let selection=UUID()
        route.request=MediaStart(mediaWindow:target,selection:selection,compactVideo:RemoteQuality.selected.compact(metered:RoutedPreview.metered),quality:RemoteQuality.selected.wire)
        route.selectedAt = .now
        let (stream,sink)=AsyncThrowingStream<Snapshot,Error>.makeStream(bufferingPolicy:.bufferingNewest(1))
        route.subscriber=sink
        // Relay runs during negotiation. Start a separate media deadline once ICE is ready.
        route.armDeadline(route.peer == nil ? .seconds(13) : selectionBudget)
        sink.onTermination={ [weak route] _ in Task { @MainActor in
            guard let route, route.request.selection==selection else{return}
            route.subscriber=nil
            if route.paused {return}
            route.idle=Task {
                do {try await Task.sleep(for:.milliseconds(600))} catch {return}
                if route.subscriber==nil {route.stop()}
            }
        }}
        if let peer=route.peer {
            route.switchVideo(peer)
        } else if route.worker==nil && route.migration==nil {
            route.worker=route.connect(retry:retry,replacing:false)
        }
        return stream
    }
    // Give ICE the first chance to keep the current selection alive. If it
    // stalls on an actual interface change, build one standby transport. Its
    // reader never shares a queue or replays input with the previous worker.
    static func invalidatePendingPath() {
        guard let route=current else {return}
        // A second network transition invalidates the standby's interface
        // snapshot, not the stream that is still delivering frames.
        route.pathCheck?.cancel()
        route.pathCheck=nil
        route.migration?.cancel()
        route.migration=nil
    }
    static func recoverOnPathChange()->Bool {
        guard let route=current, !route.paused, route.peer != nil, route.subscriber != nil,
              route.backup?.trickle==true else{return false}
        if route.migration != nil {return true}
        route.pathCheck?.cancel()
        route.peer?.networkChanged()
        let changed=ContinuousClock.now
        route.pathCheck=Task { @MainActor [weak route] in
            // A quiet host can take up to two seconds to refresh a static
            // desktop. An active stream gets a shorter recovery window.
            let grace:Duration = (route?.receivedAt.duration(to:changed) ?? .zero) > .milliseconds(500) ? .milliseconds(2250) : .milliseconds(1250)
            do {try await Task.sleep(for:grace)} catch {return}
            guard let route,current === route,route.subscriber != nil,route.migration==nil,
                  route.receivedAt<=changed,let peer=route.peer else{return}
            let elapsed=changed.duration(to:.now)
            let age=peer.lastPacketAge()
            if age>=0 && Duration.milliseconds(age+1)<elapsed {return}
            route.migration=route.connect(retry:1,replacing:true)
        }
        return true
    }
    private func connect(retry:Int,replacing:Bool)->Task<Void,Never> {
        Task { @MainActor in
            var promoted = !replacing
            var failure:Error?
            do {
                try await DirectPreview.stream(pairing,window:request.mediaWindow,knownCapable:true,initialVideo:true,mediaPush:true,route:self,retry:retry,replacing:replacing,beforeMedia:{
                    if replacing {
                        self.worker?.cancel()
                        self.worker=self.migration
                        self.migration=nil
                        promoted=true
                    }
                }) { frame in
                    guard !Task.isCancelled,!self.paused,frame.videoSelection==self.request.selection else{return}
                    self.receivedAt = .now
                    self.firstFrameDeadline?.cancel()
                    self.firstFrameDeadline=nil
                    self.subscriber?.yield(frame)
                }
            } catch {failure=error}
            guard !Task.isCancelled,Self.current === self else{return}
            if !promoted {
                migration=nil
                if worker != nil {return}
            } else if migration != nil {
                worker=nil;peer=nil
                return
            }
            stop(failure)
        }
    }
    fileprivate func armDeadline(_ timeout:Duration) {
        firstFrameDeadline?.cancel()
        let selection=request.selection
        firstFrameDeadline=Task { @MainActor [weak self] in
            do {try await Task.sleep(for:timeout)} catch {return}
            guard let self, !Task.isCancelled, request.selection==selection, subscriber != nil else {return}
            exceededDeadline=true
            if peer?.captureFailed() == true { stop(RoutedPreview.CaptureFailure()) }
            else { stop(LinkError("直连首帧等待超时。")) }
        }
    }
    private func stop(_ error:Error?=nil) {
        if Self.current === self {Self.current=nil}
        firstFrameDeadline?.cancel();firstFrameDeadline=nil
        pathCheck?.cancel();pathCheck=nil; migration?.cancel();migration=nil
        wake?.cancel();wake=nil;hold=nil;renewForResume=nil
        worker?.cancel();worker=nil;peer=nil
        idle?.cancel();idle=nil
        let sink=subscriber;subscriber=nil
        sink?.finish(throwing:error)
    }
}

// Only coarse candidate categories leave the device. Never report SDP or addresses.
enum DirectProbe {
    private struct Addresses {
        var v4=false, v6=false, mapped4=false, global6=false
        init(_ sdp:String) {
            for line in sdp.split(whereSeparator: { $0.isNewline }) where line.hasPrefix("a=candidate:") {
                let fields=line.split(separator:" ")
                guard fields.count >= 8, fields[2].lowercased()=="udp" else {continue}
                let ip=String(fields[4])
                if IPv4Address(ip) != nil {
                    v4=true
                    if fields[7]=="srflx" {mapped4=true}
                } else if let addr=IPv6Address(ip) {
                    v6=true
                    if addr.rawValue.first.map({ ($0 & 0xe0)==0x20 }) == true {global6=true}
                }
            }
        }
    }

    static func stalled(_ offer:String,_ answer:String,selected:Bool)->String {
        if selected {return "channel"}
        let a=Addresses(offer), b=Addresses(answer)
        if !a.v4 && !a.v6 || !b.v4 && !b.v6 {return "ice"}
        if !(a.v4 && b.v4 || a.v6 && b.v6) {return "family"}
        if a.global6 && b.global6 {return "dual6"}
        if !a.mapped4 && !b.mapped4 {return "noMap"}
        if !a.mapped4 {return "phoneMap"}
        if !b.mapped4 {return "hostMap"}
        return "bothMap"
    }

    static func shouldReportFailure(received:Bool,cancelled:Bool,expired:Bool)->Bool {
        !received && (!cancelled || expired)
    }

    // A dual-stack NWPath can list the same cellular interface twice.
    // A family prefix also probes unrelated carrier contexts on iOS.
    static func cellularScope(_ names: [String]) -> String {
        let contexts = Set(names.filter { $0.hasPrefix("pdp_ip") })
        return contexts.count > 1 ? "pdp_ip" : contexts.first ?? ""
    }

    static func initialInterface(path:NWPath)->String {
        guard path.status == .satisfied, path.usesInterfaceType(.cellular),
            !path.usesInterfaceType(.wifi), !path.usesInterfaceType(.wiredEthernet),
            !path.usesInterfaceType(.other) else{return ""}
        return cellularScope(path.availableInterfaces.filter { $0.type == .cellular }.map(\.name))
    }

    static func retryInterface(_ retry:Int, path:NWPath)->String {
        guard retry > 0, path.status == .satisfied else {return ""}
        // Full discovery expands STUN coverage, not the set of cellular
        // interfaces when the OS already identified a single data route.
        let cellular = initialInterface(path:path)
        if !cellular.isEmpty {return cellular}
        // A mixed or virtual path deliberately failed the cellular-only
        // check above. Do not widen it to all carrier interfaces on retry.
        guard !retry.isMultiple(of:2), path.usesInterfaceType(.wifi),
              !path.usesInterfaceType(.other), !path.usesInterfaceType(.wiredEthernet),
              path.availableInterfaces.contains(where: { $0.type == .wifi && $0.name.hasPrefix("en") })
        else {return ""}
        return "en"
    }
}

// Keep the dependencies of the newest picture, even if the UI was busy.
// A normal read publishes immediately. When capture falls behind, consume
// a bounded burst on this reader only, never on the input or lease queues.
struct DirectVideoReader {
    private static let chainLimit = 128
    private var chain = [DesktopFrame]()
    private var selection: UUID?
    private var instance: UUID?
    private var clock = VideoDeliveryClock()

    static func unpack(_ packet: Data) -> Snapshot? {
        guard packet.count > 4 else { return nil }
        let n = packet.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard n > 0, n < packet.count - 4,
              var snapshot = try? JSONDecoder().decode(Snapshot.self, from: packet.dropFirst(4).prefix(n)),
              var frame = snapshot.frame else { return nil }
        frame.avcPayload = Data(packet.dropFirst(4 + n))
        snapshot.motionFrames = nil
        snapshot.frame = frame
        return snapshot
    }

    mutating func next(now: () -> Double = { ProcessInfo.processInfo.systemUptime },
                       read: (Int) throws -> Snapshot?) rethrows -> Snapshot? {
        var latest: Snapshot?
        var started = 0.0
        for i in 0..<Self.chainLimit {
            guard !Task.isCancelled else { return nil }
            guard let state = try read(i == 0 ? 600 : 1), let frame = state.frame else { break }
            let arrival = now()
            if i == 0 { started = arrival }
            if selection != state.videoSelection || instance != state.instance ||
               (chain.last != nil && chain.last?.target != frame.target) {
                chain.removeAll(keepingCapacity: true)
                clock = VideoDeliveryClock()
                selection = state.videoSelection
                instance = state.instance
            }
            if frame.avcParameterSets != nil {
                chain.removeAll(keepingCapacity: true)
            } else if chain.isEmpty || chain.count >= Self.chainLimit {
                chain.removeAll(keepingCapacity: true)
                return nil
            }
            chain.append(frame)
            latest = state
            guard clock.behind(capture: frame.sampledAt, arrival: arrival),
                  arrival - started < 0.003 else { break }
        }
        guard var latest else { return nil }
        latest.motionFrames = Array(chain.dropLast())
        return latest
    }
}

@MainActor enum DirectPreview {
    static func consumePush(_ p:PeerLink,target:String,route:WindowVideoRoute?,leaseFailure:()->Error?,
                            onFirstFrame:()->Void,yield:@MainActor (Snapshot) async ->Void) async throws {
        var reported=false
        var selected=route?.request ?? MediaStart(mediaWindow:target,compactVideo:RemoteQuality.selected.compact(metered:RoutedPreview.metered),quality:RemoteQuality.selected.wire)
        try p.send(JSONEncoder().encode(selected))
        route?.peer=p
        if let route {route.selectedAt = .now;route.armDeadline(.seconds(5))}
        let began=Date()
        var ready=false
        var lastValidFrame = ContinuousClock.now
        var repairSent=false
        // Keep RTP draining while UIKit handles gestures or lays out a window.
        // Each published frame carries its decode prefix, so replacing an
        // unread snapshot never strands the decoder on a delta frame.
        let (receivedFrames,sink)=AsyncThrowingStream<Snapshot?,Error>.makeStream(bufferingPolicy:.bufferingNewest(1))
        let reader=Task.detached(priority:.userInitiated) {
            var batches = DirectVideoReader()
            do {
                while !Task.isCancelled {
                    let snapshot = try batches.next { try DirectVideoReader.unpack(p.readVideo($0)) }
                    guard !Task.isCancelled else { return }
                    sink.yield(snapshot)
                }
                sink.finish()
            } catch {sink.finish(throwing:error)}
        }
        defer {reader.cancel()}
        for try await received in receivedFrames {
            try Task.checkCancellation()
            if route?.paused == true {continue}
            if let failure=leaseFailure() {throw failure}
            if let route, selected != route.request {
                selected=route.request;ready=false
            }
            // A signalling lease may still renew after the media path has died.
            // Hosts refresh static captures within two seconds. Recover before input expires.
            let currentFrame = received?.frame != nil && (route == nil || received?.videoSelection == selected.selection)
            if !currentFrame && p.captureFailed() {throw RoutedPreview.CaptureFailure()}
            if ready && !currentFrame {
                let silence=lastValidFrame.duration(to:.now)
                if silence >= .seconds(4) {throw URLError(.timedOut)}
                // Static hosts can go two seconds between refreshes. Request
                // one clean frame before giving up on an established stream.
                if !repairSent && silence >= .milliseconds(2300) {
                    repairSent=p.requestRefresh()
                }
            }
            if !ready && received == nil && p.firstPacketAge()>=400 { _=p.requestRefresh() }
            if let route {
                if !ready && route.selectedAt.duration(to:.now) > .seconds(5) {throw LinkError("窗口视频连接超时。")}
                if received?.videoSelection != selected.selection {continue}
            }
            guard let snap = received, snap.frame != nil else {
                if !ready && Date().timeIntervalSince(began) > 5 { throw LinkError("视频连接超时。") }
                continue
            }
            guard !Task.isCancelled else{return}
            lastValidFrame = .now
            repairSent=false
            await yield(snap)
            if !ready {ready=true}
            if !reported {reported=true; onFirstFrame()}
        }
    }
    static func stream(_ pairing: Pairing,window:String?,knownCapable:Bool=false,initialVideo:Bool=false,mediaPush:Bool=false,route:WindowVideoRoute?=nil,allowTrickle:Bool=false,retry:Int=0,replacing:Bool=false,beforeMedia:(@MainActor () -> Void)?=nil,yield:@MainActor (Snapshot) async ->Void) async throws {
        let account=try CloudTransport.account(pairing), id=UUID()
        guard let device=pairing.device else {return}
        let metric="routes/"+device.uuidString.lowercased()+"/"+id.uuidString.lowercased()+"/"
        let attemptMetric = Task { _ = try? await account.post(metric+"attempt") }
        var failureStage="gather"
        var detail=""
        var gotFrame=false
        defer {
            if DirectProbe.shouldReportFailure(received:gotFrame,cancelled:Task.isCancelled,expired:route?.exceededDeadline==true) {
                let stage=failureStage
                let report=detail.isEmpty ? nil : try? JSONEncoder().encode(["reason":detail])
                Task {await attemptMetric.value; _ = try? await account.post(metric+stage,data:report)}
            }
        }
        var iface=""
        #if os(iOS)
        if ConnectionPreference.selected != .tailscale {
            iface=DirectProbe.retryInterface(retry,path:RoutedPreview.currentPath)
        }
        #endif
        #if DEBUG && os(iOS)
        if ProcessInfo.processInfo.arguments.contains("--verify-cellular") { iface="pdp_ip" }
        #endif
        var canVideo=initialVideo
        if !knownCapable {
            let status=try await CloudTransport.exchange(.status,pairing:pairing,using:account)
            guard status.supportsPeer==true else {throw LinkError("电脑端未提供直连能力。")}
            canVideo=status.supportsVideo==true
        }
        let trickle=allowTrickle || route?.backup?.trickle==true
        let warm = mediaPush && retry==0 && iface.isEmpty ? WindowPreviewOffer.take(device:device,server:account.serviceHost) : nil
        #if os(iOS)
        // A speculative standby can fail while the original peer keeps
        // displaying video. Count a reconnect only when it takes over.
        var trace=replacing ? nil : OpeningTrace.current
        trace?.attempt(warm:warm != nil)
        let panel = trace?.progress?.ready == false ? trace?.progress : nil
        let probe = panel?.begin() ?? 0
        defer {
            if DirectProbe.shouldReportFailure(received:gotFrame,cancelled:Task.isCancelled,expired:route?.exceededDeadline==true) {
                panel?.failed(probe)
            }
        }
        #endif
        var prepared = try warm ?? WindowPreviewOffer(device:device,server:account.serviceHost,interface:iface,video:mediaPush,thorough:retry>0)
        defer {prepared.close()}
        let offer:String
        do {offer=try await prepared.localOffer(trickle:trickle)}
        catch {
            try Task.checkCancellation()
            guard warm != nil else {throw error}
            prepared.close()
            prepared=try WindowPreviewOffer(device:device,server:account.serviceHost,interface:iface,video:mediaPush,thorough:retry>0)
            offer=try await prepared.localOffer(trickle:trickle)
        }
        let p=prepared.peer
        p.setRouteScope(prepared.device.uuidString + (RoutedPreview.metered ? "/metered" : "/local"))
        try Task.checkCancellation()
        failureStage="signal"
        let negotiationStarted=ContinuousClock.now
        let state=try await CloudTransport.exchange(.peerOffer(id,offer),pairing:pairing,using:account)
        try Task.checkCancellation()
        guard let answer=state.peerAnswer else {return}
        #if os(iOS)
        trace?.mark("signal")
        #endif
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--verify-cellular") || ProcessInfo.processInfo.arguments.contains("--verify-direct") {
            func types(_ s:String)->[String] { s.components(separatedBy:" typ ").dropFirst().map { String($0.prefix(while:{$0.isLetter})) } }
            print("Sharkode ICE candidate types:",types(offer),types(answer))
        }
        #endif
        failureStage="ice"
        do {try await background { try p.accept(answer) }}
        catch {detail="answer";throw error}
        let gathering=Task { @MainActor in
            guard trickle else {return}
            // Retry an incomplete final snapshot only inside the original ICE window.
            // Anchor to ICE start so a slow reply consumes the scheduled wait.
            let start = ContinuousClock.now
            let deadline = start.advanced(by:.milliseconds(4800))
            var earliest = start
            for ms in [0,80,230,480,850,1250,1700,2250,2900,3550,4200] {
                do {
                    let target = start.advanced(by:.milliseconds(ms))
                    if ms > 0 && target < ContinuousClock.now {continue}
                    try await Task.sleep(until:max(target,earliest),clock:.continuous)
                    guard !Task.isCancelled, ContinuousClock.now < deadline else {return}
                    defer {earliest = ContinuousClock.now.advanced(by:.milliseconds(80))}
                    let sent=p.candidateBatch()
                    guard !sent.isEmpty else {return}
                    let reply=try await CloudTransport.exchange(.peerCandidates(id,sent),pairing:pairing,using:account,timeout:1.6)
                    guard !Task.isCancelled,let batch=reply.peerUpdates else {return}
                    try p.applyBatch(batch)
                    if p.exchangeDone(sent) {return}
                } catch {if Task.isCancelled {return}}
            }
        }
        defer {gathering.cancel()}
        #if os(iOS)
        let sampling = Task { @MainActor in
            while let panel, !panel.ready, !Task.isCancelled {
                guard let raw = try? await background({ p.connectionProgress() }), !Task.isCancelled else {return}
                panel.sample(raw,attempt:probe)
                do {try await Task.sleep(for:.milliseconds(350))} catch {return}
            }
        }
        defer {sampling.cancel()}
        #endif
        guard try await prepared.waitForChannel(mediaPush ? 7000 : 8500) else {
            let selected=try await background { !p.route().isEmpty }
            detail=trickle ? p.failureCategory():DirectProbe.stalled(offer,answer,selected:selected)
            throw LinkError("ICE connectivity checks timed out")
        }
        #if os(iOS)
        trace?.mark("pair",age:p.firstPairAge())
        trace?.mark("channel")
        sampling.cancel()
        Task { @MainActor in
            if let panel, !panel.ready, let raw = try? await background({ p.connectionProgress() }) {
                panel.sample(raw,attempt:probe,open:true)
            }
        }
        defer {
            let age=p.firstPacketAge()
            trace?.mark("packet",age:age)
            if mediaPush && !gotFrame && (!Task.isCancelled || route?.exceededDeadline==true) {
                trace?.mark(p.captureFailed() ? "captureError" : (age<0 ? "noPacket":"frameIncomplete"))
            }
        }
        #endif
        detail=""
        #if DEBUG
        if !iface.isEmpty || ProcessInfo.processInfo.arguments.contains("--measure-first-frame") { print("Sharkode ICE selected",p.route(),"compact",RoutedPreview.metered) }
        #endif
        try Task.checkCancellation()
        failureStage="media"
        var cursor=0.0, still=Date.distantPast
        let directInput=DirectInput(p)
        #if os(iOS)
        let audioRoute=SkyRoute(device,link:p,supported:state.remoteMicrophone==true,output:state.systemAudio==true)
        defer {audioRoute.detach()}
        let identify=Task { @MainActor in
            guard state.remoteMicrophone==true else {return}
            for _ in 0..<50 {
                guard !Task.isCancelled else {return}
                if p.micReady() {
                    if let key=SkyTalk.identity(device) {
                        try? p.sendMic(Data([13])+key)
                        try? await Task.sleep(for:.milliseconds(180))
                        if !Task.isCancelled {try? p.sendMic(Data([13])+key)}
                    }
                    return
                }
                try? await Task.sleep(for:.milliseconds(60))
            }
        }
        defer {identify.cancel()}
        #else
        if state.remoteMicrophone==true {try? p.openMic()}
        #endif
        if state.independentInput==true {try? p.openInput();DirectInput.routes[device]=directInput}
        defer {if DirectInput.routes[device] === directInput {DirectInput.routes[device]=nil}}
        let pipe=PeerPointer()
        defer {if PeerPointer.routes[device] === pipe {PeerPointer.routes[device]=nil};pipe.close()}
        // Authority still expires on the host. A signalling round trip must not stall input or capture.
        var leaseFailure:Error?
        let heartbeat=Task { @MainActor in
            do {
                var early=negotiationStarted.duration(to:.now) > .seconds(3)
                while !Task.isCancelled {
                    if !early {try await Task.sleep(for:.seconds(5))}
                    early=false
                    if route?.paused == true {continue}
                    // Retry brief signalling outages while the host still owns the lease.
                    // Explicit denials propagate immediately. Only the host can renew it.
                    let retryUntil = ContinuousClock.now.advanced(by:.seconds(8))
                    let revision=route?.holdRevision
                    while !Task.isCancelled && route?.paused != true {
                        do {
                            _ = try await CloudTransport.exchange(.peerLease(id),pairing:pairing,using:account,timeout:2)
                            break
                        } catch where route?.holdRevision != revision {
                            break // A parked host has already revoked the previous grant.
                        } catch let network as URLError where [.timedOut,.networkConnectionLost,.cannotConnectToHost].contains(network.code) {
                            guard ContinuousClock.now.advanced(by:.seconds(2)) < retryUntil else {throw network}
                            try await Task.sleep(for:.milliseconds(300))
                        }
                    }
                }
            } catch { if !Task.isCancelled { leaseFailure=error } }
        }
        defer { heartbeat.cancel() }
        var prefix=[DesktopFrame]()
        let videoTarget=window ?? (state.displayVideo==true ? "$main-display":nil)
        if mediaPush,state.mediaPush==true,canVideo,let target=videoTarget {
            if route != nil && state.switchesVideoWindow != true {throw LinkError("电脑端直连能力已变化。")}
            let rpcDevice = state.directRPC==true && route != nil ? pairing.device : nil
            defer { if let key=rpcDevice, DirectRequests.routes[key]?.0 === p { DirectRequests.routes.removeValue(forKey:key) } }
            try Task.checkCancellation()
            #if os(iOS)
            if replacing {
                trace=OpeningTrace.current
                trace?.attempt(warm:false)
            }
            #endif
            beforeMedia?()
            route?.renewForResume=nil
            if state.backgroundHold == true {
                route?.renewForResume={ ticket in
                    let current=try CloudTransport.account(pairing)
                    guard current.token==account.token else {throw CancellationError()}
                    let status=try await CloudTransport.exchange(.peerLease(ticket),pairing:pairing,using:current,timeout:1.5)
                    guard status.instance==state.instance else {throw URLError(.networkConnectionLost)}
                }
            }
            do { try await consumePush(p,target:target,route:route,leaseFailure:{leaseFailure},onFirstFrame:{
                #if os(iOS)
                trace?.mark("packet",age:p.firstPacketAge())
                #endif
                gotFrame=true
                if let key=rpcDevice {DirectRequests.routes[key]=(p,pairing,state.companionPreview == true)}
                Task {await attemptMetric.value; _ = try? await account.post(metric+"direct")}
            },yield:yield) } catch {
                try Task.checkCancellation()
                if p.captureFailed() {throw RoutedPreview.CaptureFailure()}
                throw error
            }
            return
        }
        if mediaPush {throw LinkError("视频连接未就绪。")}
        var busyRetries=0
        // Windows polling peers only understand screen/window, even if the
        // encoder becomes available mid-session. Negotiate push on the next open.
        var needsStill = !canVideo, videoEnabled=state.hostPlatform != "windows", video=canVideo, detailed=false, fast=0, slow=0
        while !Task.isCancelled {
            if let leaseFailure { throw leaseFailure }
            let req:Request
            if videoEnabled, video, let window=videoTarget, !needsStill {req = detailed ? .detailedWindow(window,cursor) : .videoWindow(window,cursor)} else {req=window.map(Request.window) ?? .screen; still=Date()}
            let bytes:Data
            if let item=pipe.item {
                pipe.item=nil;pipe.flight=item.1
                bytes=try JSONEncoder().encode(DeltaRequest(req:req,after:prefix.last?.id,pointer:item.0))
            }else if state.deltaVideo==true,let last=prefix.last {bytes=try JSONEncoder().encode(DeltaRequest(req:req,after:last.id))}else{bytes=try JSONEncoder().encode(req)}
            let start=ProcessInfo.processInfo.systemUptime
            let raw=try await background { try p.send(bytes);return try p.read(3500) }
            try Task.checkCancellation()
            pipe.flight?.resume();pipe.flight=nil
            let reply=try await background {try JSONDecoder().decode(Reply.self,from:raw)}
            if case .rejected(let message)=reply, message=="正在刷新画面。", busyRetries<12 {
                busyRetries+=1;try await Task.sleep(for:.milliseconds(25));continue
            }
            guard case .state(var frame)=reply else {
                // A host can support JPEG while VideoToolbox or ScreenCaptureKit cannot start a stream.
                if case .videoWindow=req {videoEnabled=false;continue}
                if case .detailedWindow=req {videoEnabled=false;continue}
                return
            }; busyRetries=0
            if frame.unchanged==true {needsStill=Date().timeIntervalSince(still)>=2.8;continue}
            needsStill=false
            guard let picture=frame.frame else {return}
            if picture.avcPayload != nil {
                let fresh=(frame.motionFrames ?? [])+[picture]
                if frame.deltaVideo==true {prefix.append(contentsOf:fresh)} else {prefix=fresh}
                // Deliver all newly received frames even when this reply crosses a keyframe.
                // Trim the retained GOP only after preparing the consumer snapshot.
                guard prefix.first?.avcParameterSets != nil,prefix.count<=128 else {prefix=[];cursor=0;continue}
                frame.motionFrames=Array(prefix.dropLast())
                if let k=prefix.lastIndex(where:{$0.avcParameterSets != nil}),k>0 {prefix.removeFirst(k)}
            } else {prefix=[]}
            video=frame.supportsVideo==true;cursor=picture.sampledAt ?? 0
            let elapsed=ProcessInfo.processInfo.systemUptime-start
            if picture.avcPayload != nil {
                fast=elapsed<0.11 ? fast+1 : 0;slow=elapsed>0.26 ? slow+1 : 0
                if fast>=12 {detailed=true};if slow>=3 {detailed=false}
            }
            await yield(frame)
            if !gotFrame {gotFrame=true
                if state.peerPointer==true {PeerPointer.routes[device]=pipe}
                still=Date()
                print("Sharkode direct preview received on \(p.route()) (\(raw.count) bytes)")
                Task { await attemptMetric.value; _=try? await account.post(metric+"direct") }
            }
            if !videoEnabled || !video || videoTarget==nil {try await Task.sleep(for:.seconds(max(0,1.0/30-elapsed)))}
        }
    }
}
#endif

#if canImport(SharkPeer)
typealias HostPeerSession = PeerHost
#else
@MainActor final class HostPeerSession {
    var releaseInput:@MainActor ()->Void = {}
    func stop(){}
    func candidates(_ id:UUID,_ update:String)->String? {nil}
    func renew(_ id:UUID)->Bool{false}
    func answer(_ id:UUID,_ offer:String,server:String,handle:@escaping @MainActor(Request) async -> Reply) async throws -> String {throw LinkError("直连组件不可用。")}
}
#endif

#if canImport(SharkPeer)
// Establish one display route before presenting any pixels. A capable Mac never
// presents compatibility screenshots during ICE negotiation.
enum RoutedPreview {
    private struct PathKey: Equatable {
        let online, ipv4, ipv6: Bool
        let interfaces: [Int]
        init(_ path: NWPath) {
            online = path.status == .satisfied
            ipv4 = path.supportsIPv4
            ipv6 = path.supportsIPv6
            interfaces = Set(path.availableInterfaces.filter { path.usesInterfaceType($0.type) }.map(\.index)).sorted()
        }
    }
    @MainActor private static let network: NWPathMonitor = {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let key = PathKey(path)
            Task { @MainActor in
                defer { lastNetwork = key }
                guard let lastNetwork, lastNetwork != key else {return}
                WindowPreviewOffer.discard()
                WindowVideoRoute.invalidatePendingPath()
                guard path.status == .satisfied else {return}
                if WindowVideoRoute.recoverOnPathChange() {return}
                #if os(iOS)
                // Keep a live relay while probing a newly available address family.
                if lastNetwork.online && SkyRoute.retryOnNewPath() {return}
                #endif
                WindowVideoRoute.discard()
                NotificationCenter.default.post(name:routeChanged,object:nil)
            }
        }
        monitor.start(queue: DispatchQueue(label: "Sharkode.preview.network"))
        return monitor
    }()
    @MainActor private static var lastNetwork:PathKey?
    static let routeChanged = Notification.Name("SharkodeVideoPathChanged")
    @MainActor static var metered:Bool {
        let path = currentPath
        return path.usesInterfaceType(.cellular) || path.isExpensive || path.isConstrained
    }
    @MainActor static var currentPath: NWPath { network.currentPath }
    static func isTemporaryDisconnect(_ error:Error) -> Bool {
        let cause = error as NSError
        if cause.domain == NSPOSIXErrorDomain {
            return [Int(ENOTCONN),Int(ECONNRESET),Int(EPIPE),Int(ETIMEDOUT)].contains(cause.code)
        }
        // URLSession and stored task errors may bridge to NSError.
        if cause.domain == NSURLErrorDomain {
            return [NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut, NSURLErrorCannotConnectToHost].contains(cause.code)
        }
        return false
    }

    private typealias Output = AsyncThrowingStream<Snapshot,Error>.Continuation

    @MainActor private static func relay(_ p:Pairing,window:String?,output:Output) async throws {
        #if os(iOS)
        let idle=RelayIdle.shared
        let token=idle.begin(p)
        defer {idle.end(token)}
        while !Task.isCancelled {
            try await idle.conserve(p,window:window,token:token){output.yield($0)}
            do {return try await liveRelay(p,window:window,output:output)}
            catch is RelayIdle.Slow {continue}
        }
        #else
        try await liveRelay(p,window:window,output:output)
        #endif
    }

    @MainActor private static func liveRelay(_ p:Pairing,window:String?,output:Output) async throws {
        var retries=0
        while !Task.isCancelled {
            let started=ProcessInfo.processInfo.systemUptime
            do {
                let session=UUID()
                let account=try CloudTransport.account(p)
                #if os(iOS)
                let panel = OpeningTrace.current?.progress
                panel?.server(session,phase:2)
                defer {
                    if Task.isCancelled {panel?.cancelServer(session)}
                    else {panel?.server(session,phase:1)}
                }
                #endif
                let viewer=try PreviewViewer(account:account,pairing:p,session:session)
                defer { viewer.close() }
                let opened: Snapshot
                do {
                    opened = try await CloudTransport.exchange(.openPreview(window ?? "$main-display",session,quality:RemoteQuality.selected.wire),pairing:p,using:account,timeout:4)
                } catch let restriction as RelayRestriction {
                    #if os(iOS)
                    panel?.server(session,phase:5)
                    #endif
                    throw restriction
                }
                try Task.checkCancellation()
                #if os(iOS)
                if let panel, !panel.ready {
                    panel.server(session,phase:4)
                    viewer.measurePing { ms in panel.server(session,phase:4,ms:ms) }
                }
                #endif
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--measure-first-frame") { print("Sharkode relay opened",metered) }
                #endif
                #if os(iOS)
                defer {if let device=p.device,SkyRoute.relay[device]==session {SkyRoute.relay[device]=nil}}
                #endif
                try await viewer.consume(expectedInstance:opened.instance) { state in
                    guard !Task.isCancelled, let frame=state.frame else {return}
                    #if os(iOS)
                    try RelayIdle.shared.frame()
                    OpeningTrace.current?.relay(frame.id,session:session)
                    if let device=p.device {SkyRoute.relay[device]=session}
                    #endif
                    output.yield(state)
                }
                break
            } catch let network where isTemporaryDisconnect(network) {
                try Task.checkCancellation()
                if ProcessInfo.processInfo.systemUptime-started>30 {retries=0}
                guard retries<3 else{throw network}
                try await Task.sleep(for:.milliseconds(350 << retries));retries+=1
            }
        }
    }

    private typealias Reading = @MainActor @Sendable () -> (active:Bool,burst:Bool,video:Bool)

    // Polling uses independent snapshots. Keep them visible through ICE negotiation,
    // then discard any in-flight relay reply after direct takeover.
    @MainActor private static func snapshots(_ p:Pairing, window:String?, reading:@escaping Reading, output:Output) async throws {
        #if os(iOS)
        let idle=RelayIdle.shared
        let token=idle.begin(p)
        defer {idle.end(token)}
        while !Task.isCancelled {
            try await idle.conserve(p,window:window,token:token){output.yield($0)}
            do {return try await snapshotStream(p,window:window,reading:reading,output:output)}
            catch is RelayIdle.Slow {continue}
        }
        #else
        try await snapshotStream(p,window:window,reading:reading,output:output)
        #endif
    }
    @MainActor private static func snapshotStream(_ p:Pairing, window:String?, reading:@escaping Reading, output:Output) async throws {
        #if os(iOS)
        let session = UUID()
        let panel = OpeningTrace.current?.progress
        panel?.server(session,phase:2)
        defer {
            if Task.isCancelled {panel?.cancelServer(session)}
            else {panel?.server(session,phase:1)}
        }
        #endif
        do {
            for try await frame in CloudTransport.relayFrames(p,window:window,reading:reading) {
                try Task.checkCancellation()
                guard frame.frame != nil else {continue}
                #if os(iOS)
                try RelayIdle.shared.frame()
                if panel?.ready == false {panel?.server(session,phase:4)}
                #endif
                output.yield(frame)
            }
        } catch let denied as RelayRestriction {
            #if os(iOS)
            panel?.server(session,phase:5)
            #endif
            throw denied
        }
    }

    // A paired host can explicitly distinguish a capture failure from packet loss.
    struct CaptureFailure: LocalizedError {
        var errorDescription:String? {"电脑已连接，但无法采集画面。请检查电脑录屏权限或重新选择窗口。"}
    }
    // Only run relay after both direct attempts have failed.
    @MainActor fileprivate final class Backup {
        var task:Task<Void,Never>?
        var probing=false
        var finalProbeAvailable=false
        var trickle=false
        var failure:Error?
        func stop() {
            task?.cancel()
            task=nil
            finalProbeAvailable=false
            failure=nil
        }
    }

    @MainActor private static func directFirst(_ p:Pairing,window:String?,host:Snapshot,output:Output,reading:Reading? = nil) async throws {
        let backup=Backup()
        backup.trickle=host.trickleV1==true
        defer {backup.stop()}
        func startBackup() {
            guard backup.task == nil else {return}
            backup.task=Task { @MainActor in
                do {
                    try Task.checkCancellation()
                    if let reading {
                        try await snapshots(p,window:window,reading:reading,output:output)
                    } else {
                        try await relay(p,window:window,output:output)
                    }
                    throw URLError(.networkConnectionLost)
                } catch {
                    guard !Task.isCancelled else {return}
                    // A slow or unavailable backup cannot preempt a live ICE attempt.
                    if backup.probing || (error is RelayRestriction && backup.finalProbeAvailable) {
                        backup.failure=error
                    }
                    else {output.finish(throwing:error)}
                }
            }
        }
        var failures=0
        var stillFallback=false
        var resuming=reading == nil && WindowVideoRoute.resuming(p)
        while !Task.isCancelled {
            backup.probing=true
            do {
                if reading != nil || stillFallback {
                    try await DirectPreview.stream(p,window:window,knownCapable:true,initialVideo:false,mediaPush:false,allowTrickle:backup.trickle,retry:failures) { frame in
                        guard !Task.isCancelled, frame.frame != nil else {return}
                        stillFallback=false
                        if backup.task != nil {backup.stop()}
                        failures=0
                        #if os(iOS)
                        OpeningTrace.current?.direct(frame.frame)
                        #endif
                        output.yield(frame)
                    }
                } else if host.switchesVideoWindow != true {
                    // Non-switchable push hosts need a fresh peer per target. Keep the
                    // relay running until the new channel delivers video.
                    try await DirectPreview.stream(p,window:window,knownCapable:true,initialVideo:true,mediaPush:true,allowTrickle:backup.trickle,retry:failures) { frame in
                        guard !Task.isCancelled, frame.frame?.avcPayload != nil else {return}
                        if backup.task != nil {backup.stop()}
                        failures=0
                        #if os(iOS)
                        OpeningTrace.current?.direct(frame.frame)
                        #endif
                        output.yield(frame)
                    }
                } else {
                    for try await frame in WindowVideoRoute.frames(p,host:host.instance,target:window ?? "$main-display",backup:backup,retry:failures) {
                        try Task.checkCancellation()
                        // Only a matching selection reaches this stream. ICE alone is not a picture.
                        if backup.task != nil {backup.stop()}
                        resuming=false
                        if failures != 0 {failures=0}
                        #if os(iOS)
                        OpeningTrace.current?.direct(frame.frame)
                        #endif
                        output.yield(frame)
                    }
                }
            } catch is CancellationError {throw CancellationError()}
            catch let error as CaptureFailure {
                try Task.checkCancellation()
                // A working Pro relay stays visible. A still request always names
                // the original target. Never replace a window with a desktop crop.
                if backup.task == nil || backup.failure is RelayRestriction {
                    guard !stillFallback else {throw error}
                    stillFallback=true
                    backup.stop()
                    resuming=false
                    continue
                }
            }
            catch {try Task.checkCancellation()}
            try Task.checkCancellation()
            backup.probing=false
            if stillFallback {throw CaptureFailure()}
            // Suspension can keep Swift objects alive after the system has
            // already torn down ICE. Give a new offer its normal direct grace.
            if resuming {
                resuming=false
                continue
            }
            if let error=backup.failure {throw error}
            if failures==0 {
                // Full discovery gets its own attempt even on metered paths.
                failures=1
                try await Task.sleep(for:.milliseconds(180))
                continue
            }
            // Keep the denied backup task as a sentinel. Only its first
            // interval may lead to an extra direct-only attempt.
            backup.finalProbeAvailable = failures == 1
            startBackup()
            let delay=Duration.seconds([1,4,9,20][min(3,failures-1)])
            #if os(iOS)
            if let device=p.device {try await SkyRoute.pause(device,for:delay)}
            else {try await Task.sleep(for:delay)}
            #else
            try await Task.sleep(for:delay)
            #endif
            failures += 1
        }
    }

    static func frames(_ p:Pairing,window:String?,knownHost:Snapshot?,reading:@escaping @MainActor @Sendable ()->(active:Bool,burst:Bool,video:Bool))->AsyncThrowingStream<Snapshot,Error>{
        AsyncThrowingStream(bufferingPolicy:.bufferingNewest(1)){ output in
            let task=Task { @MainActor in
                do {
                    let host:Snapshot
                    if let knownHost,knownHost.supportsPeer != nil {host=knownHost}
                    else {
                        if let device = p.device, !WindowVideoRoute.canReuse(p) {
                            WindowPreviewOffer.prepare(device: device, server: p.serviceHost)
                        }
                        host=try await CloudTransport.exchange(.status,pairing:p)
                    }
                    try Task.checkCancellation()
                    #if os(iOS)
                    OpeningTrace.current?.observe(host)
                    #endif
                    let modern=host.mediaPush==true && host.supportsVideo==true
                    if host.supportsPeer == true {
                        let push = modern && (host.switchesVideoWindow == true || window != nil || host.displayVideo == true)
                        try await directFirst(p,window:window,host:host,output:output,reading:push ? nil : reading)
                    } else if modern {
                        try await relay(p,window:window,output:output)
                    } else {
                        try await snapshots(p,window:window,reading:reading,output:output)
                    }
                    output.finish()
                } catch {output.finish(throwing:error)}
            }
            output.onTermination={_ in task.cancel()}
        }
    }
}
#endif

#if os(macOS) && canImport(SharkPeer)
import ScreenCaptureKit
import CoreMedia

// A separate audio-only stream keeps the video encoder and the microphone lane untouched.
// No screen output, microphone input or files are attached to this stream.
private final class SystemAudioCapture:NSObject,SCStreamOutput,SCStreamDelegate {
    private let link:PeerLink
    private let ticket:Int64
    private let queue=DispatchQueue(label:"cn.sharkode.system-output",qos:.userInitiated)
    private var pending=Data()
    private let lock=NSLock()
    private var running=true
    private var live:Bool {lock.withLock {running}}
    private func finish(){lock.withLock {running=false}}
    init(_ link:PeerLink,_ ticket:Int64){self.link=link;self.ticket=ticket}
    func stream(_ stream:SCStream,didStopWithError error:Error){finish()}
    func stream(_ stream:SCStream,didOutputSampleBuffer sample:CMSampleBuffer,of type:SCStreamOutputType){
        guard type == .audio,live,link.speakerRequest()==ticket else{return}
        guard let format=sample.formatDescription?.audioStreamBasicDescription,
              format.mChannelsPerFrame==1,format.mSampleRate==48000,format.mBitsPerChannel==32,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              let block=sample.dataBuffer else {finish();return}
        var bytes=0,pointer:UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block,atOffset:0,lengthAtOffsetOut:&bytes,totalLengthOut:nil,dataPointerOut:&pointer)==noErr,
              let pointer else{return}
        let data=UnsafeRawPointer(pointer).assumingMemoryBound(to:Float.self)
        for i in stride(from:1,to:min(sample.numSamples,bytes/4),by:2) {
            let mean=(data[i-1]+data[i])*0.5
            var value=Int16(max(-1,min(1,mean.isFinite ? mean:0))*32767).littleEndian
            withUnsafeBytes(of:&value){pending.append(contentsOf:$0)}
            if pending.count==960 {
                _=link.sendSpeaker(ticket,pcm:pending);pending.removeAll(keepingCapacity:true)
            }
        }
    }
    @MainActor static func serve(_ p:PeerLink,alive:()->Bool,watching:()->Bool) async {
        var failed:Int64=0
        while alive() && !Task.isCancelled {
            try? await Task.sleep(for:.milliseconds(120))
            let id=p.speakerRequest()
            guard id>0,alive(),watching() else {continue}
            if failed==id {_=p.sendSpeaker(id,pcm:Data([2]));continue}
            let source=SystemAudioCapture(p,id)
            do {
                let content=try await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly:true)
                guard let display=content.displays.first else {failed=id;continue}
                let config=SCStreamConfiguration()
                config.capturesAudio=true;config.excludesCurrentProcessAudio=true
                config.channelCount=1;config.sampleRate=48000
                config.width=2;config.height=2;config.minimumFrameInterval=CMTime(value:1,timescale:1)
                let filter=SCContentFilter(display:display,excludingWindows:[])
                let stream=SCStream(filter:filter,configuration:config,delegate:source)
                try stream.addStreamOutput(source,type:.audio,sampleHandlerQueue:source.queue)
                guard alive(),watching(),p.speakerRequest()==id else {continue}
                try await stream.startCapture()
                var tick=0
                while !Task.isCancelled,source.live,alive(),watching(),p.speakerRequest()==id {
                    if tick%6==0 {_=p.sendSpeaker(id,pcm:Data([1]))}
                    tick+=1
                    try? await Task.sleep(for:.milliseconds(100))
                }
                if !source.live {failed=id}
                source.finish()
                try? await stream.stopCapture()
            } catch {failed=id;source.finish()}
        }
        p.setSpeakerAllowed(false)
    }
}
#endif
