import Foundation
import CryptoKit
import VideoToolbox
import CoreImage

struct WindowTarget: Codable, Identifiable, Hashable {
    var isDisplay: Bool { id == "desktop" || id.hasPrefix("$display-") }
    let id: String
    let app: String
    let title: String
    var icon: Data? = nil
    var watchHandle: String? = nil
    var outsideCurrentSpace: Bool? = nil
}

struct DesktopFrame: Codable {
    var id: UUID
    var jpeg: Data
    let target: String
    var avcParameterSets: [Data]? = nil
    var avcPayload: Data? = nil
    var sampledAt: Double? = nil
}

enum ConnectionPreference: String, CaseIterable {
    case auto, native, tailscale

    static let key = "remoteConnectionPreference"
    static var selected: Self {
        Self(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .auto
    }
    var title: String {
        switch self {
        case .auto: return "全自动"
        case .native: return "原生直连优先"
        case .tailscale: return "Tailscale 优先"
        }
    }
}

// A maximum idle time for the negotiated transport, never a longer input grant.
enum BackgroundConnection: Int, CaseIterable {
    case disconnect = 0, halfMinute = 30, minute = 60, threeMinutes = 180, fiveMinutes = 300
    static let key = "backgroundConnectionSeconds"
    static var selected: Self {
        guard let seconds = UserDefaults.standard.object(forKey:key) as? Int else { return .minute }
        return Self(rawValue:seconds) ?? .minute
    }
    var title: String {
        switch self {
        case .disconnect: return "立即断开"
        case .halfMinute: return "30 秒后"
        case .minute: return "1 分钟后"
        case .threeMinutes: return "3 分钟后"
        case .fiveMinutes: return "5 分钟后"
        }
    }
}

enum RemoteQuality:String,CaseIterable {
    case auto, smooth, hd, original
    static let key="remoteVideoQuality"
    static var selected:Self { Self(rawValue:UserDefaults.standard.string(forKey:key) ?? "") ?? .auto }
    var wire:String? { self == .auto ? nil:rawValue }
    var title:String { switch self { case .auto:return "自动";case .smooth:return "流畅";case .hd:return "高清";case .original:return "原画" } }
    func compact(metered:Bool)->Bool { self == .smooth || (self == .auto && metered) }
}

enum PeerCapture {
    @TaskLocal static var companion = false
    @TaskLocal static var quality:RemoteQuality = .auto
    @TaskLocal static var weakDirect = false
    @TaskLocal static var compactVideo = false
    @TaskLocal static var prioritizeFrames = false
    @TaskLocal static var paceVideo = false
    @TaskLocal static var relayBitrate: Int?
    @TaskLocal static var selection:UUID?
    @TaskLocal static var refreshVideo = false
    @TaskLocal static var detailed = false
    @TaskLocal static var mediaTrack = false
}
// Only these host-defined chords are shown on a paired phone. Older hosts use Esc.
enum PrivacyExitKey {
    static let choices = ["Esc", "Shift+Esc"] + "ABCDEFGHIJKLMNOPQRSTUVWXYZ".map { "Ctrl+Shift+" + String($0) }
    static func normalized(_ value: String?) -> String {
        guard let value, choices.contains(value) else { return "Esc" }
        return value
    }
}

struct Snapshot: Codable {
    let instance: UUID
    let computer: String
    let inputEnabled: Bool
    var frame: DesktopFrame?
    var windows: [WindowTarget]?
    var privacyAllowed: Bool? = nil
    var privacyActive: Bool? = nil
    var privacyExitKey: String? = nil
    var motionFrames: [DesktopFrame]? = nil
    var supportsLivePreview: Bool? = nil
    var displayVideo:Bool?=nil
    var mediaPush:Bool? = nil
    var switchesVideoWindow:Bool? = nil
    var backgroundHold:Bool? = nil
    var videoSelection:UUID? = nil
    var supportsAttachments:Bool? = nil
    var attachmentResult:String? = nil
    var hostPlatform:String? = nil
    var directRPC:Bool? = nil
    var companionPreview:Bool? = nil
    var independentInput:Bool? = nil
    var remoteMicrophone:Bool? = nil
    var systemAudio:Bool? = nil
    var peerPointer:Bool? = nil
    var deltaVideo:Bool? = nil
    var supportsPeer: Bool? = nil
    var peerAnswer: String? = nil
    var trickleV1:Bool? = nil
    var peerUpdates:String? = nil
    var desktopBuild:Int? = nil
    var supportsVideo: Bool? = nil
    var unchanged: Bool? = nil
    var supportsMotionFrames: Bool? = nil
    var supportsMacGestures:Bool? = nil
    var supportsPointerPad: Bool? = nil
    var supportsManualInput: Bool? = nil
    var supportsCommandHold:Bool? = nil
    var supportsWindowsKeys:Bool? = nil
    var supportsLiveDrag: Bool? = nil
    var supportsRelativePad: Bool? = nil
    var relayRelativePad: Bool? = nil
    var supportsFluidScroll: Bool? = nil
    var inputReadBack: Bool?
    var supportsClipboard: Bool? = nil
    var clipboardText: String? = nil
}

enum Gesture: Codable {
    case padDrag(Double,Double,Double,Double), padRotate(Bool), padDouble(Double,Double)
    case padWheel(Double,Double,Int,Int), secondaryClick(Double,Double), spaceSwipe(String)
    case padRelative(String,Double,Double)
    case pointerMove(Double,Double)
    case manualKey(String), manualText(String)
    case click(Double, Double)
    case scroll(Double, Double, Int)
    case scrollPixels(Double, Double, Int) // signed ten-thousandths of the captured window height
    case type(String, Bool)
}

enum CommandPhase:String { case down, keep, up }
extension Gesture {
    static func command(_ phase:CommandPhase,_ id:UUID)->Gesture {
        .manualKey("command."+phase.rawValue+"."+id.uuidString)
    }
    var commandHold:(CommandPhase,UUID)? {
        guard case .manualKey(let key)=self,key.hasPrefix("command.") else{return nil}
        let parts=key.split(separator:".",omittingEmptySubsequences:false)
        guard parts.count==3,let phase=CommandPhase(rawValue:String(parts[1])),let id=UUID(uuidString:String(parts[2])) else{return nil}
        return (phase,id)
    }

    var isPointerMotion:Bool {
        switch self {case .pointerMove, .padRelative("move",_,_): return true;default:return false}
    }
    // Continuous deltas still require receipts on the wire, unlike plain pointer motion.
    var isContinuousDelta: Bool {
        switch self {
        case .scrollPixels, .padWheel, .padRelative("wheel", _, _), .padRelative("dragMove", _, _):
            return true
        default: return false
        }
    }
    var isPrimaryClick:Bool {
        switch self {case .click,.padRelative("click",_,_):return true;default:return false}
    }
}
struct DesktopAction: Codable {
    let id: UUID
    let instance: UUID
    let frame: UUID
    let gesture: Gesture
    var focus: UUID?
}

struct AttachmentPacket: Codable {
    let id: UUID
    let instance: UUID
    let window: String
    var windowTitle: String? = nil
    let name: String
    let size: Int64
    let offset: Int64
    let operation: String
    var bytes: Data?
}
// clipboard("read", nil) or clipboard("write", text): plain text only, as on
// the Windows host. Encodes as {"clipboard":{"_0":"read"}}.
enum ClipboardText {
    static let limit = 256 << 10
    static func valid(_ text: String) -> Bool { text.utf8.count <= limit && !text.contains("\0") }
}
enum Request: Codable { case clipboard(String, String?); case privacyScreen(UUID, UUID, String); case attachment(AttachmentPacket); case detailedWindow(String,Double), peerOffer(UUID,String), peerCandidates(UUID,String), peerLease(UUID), status, screen, windows, window(String), readingWindow(String, Double), videoWindow(String, Double), openPreview(String, UUID, quality:String? = nil), revealWindow(String), control(DesktopAction) }
enum Reply: Codable { case state(Snapshot), rejected(String) }

struct LinkError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum SharkodeService {
    static let activeHost = "gateway.example.invalid"
    static let previousHost = "legacy.example.invalid"
    // The first production endpoint is also the original local keychain namespace.
    static let originalHost = "192.0.2.45"
    static func host(_ stored: String, port: UInt16) -> String {
        if port == 443 && [originalHost, "preview.example.invalid", previousHost, activeHost].contains(stored.lowercased()) {
            return activeHost
        }
        return stored
    }
}

struct Pairing: Codable {
    var serviceHost: String { SharkodeService.host(host, port: port) }
    let host: String
    let port: UInt16
    let secret: Data
    var device: UUID?
    var claim: String?

    var link: String {
        var parts = URLComponents()
        parts.scheme = "sharkode"
        parts.host = serviceHost
        parts.port = Int(port)
        if let device { parts.queryItems = [URLQueryItem(name: "device", value: device.uuidString.lowercased())] }
        if let claim { parts.queryItems?.append(URLQueryItem(name: "claim", value: claim)) }
        parts.fragment = secret.base64EncodedString()
        return parts.string ?? ""
    }
    init(host: String, port: UInt16, secret: Data) {
        self.host = host
        self.port = port
        self.secret = secret
    }
    init(link: String) throws {
        guard let parts = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["sharkode", "pulselink"].contains(parts.scheme?.lowercased() ?? ""), let host = parts.host, !host.isEmpty,
              let number = parts.port, let port = UInt16(exactly: number), port > 0,
              let encoded = parts.fragment, let secret = Data(base64Encoded: encoded), secret.count == 32
        else { throw LinkError("配对信息无效，请重新扫描电脑上的二维码。") }
        self.init(host: host, port: port, secret: secret)
        if let cloud = parts.queryItems?.first(where: { $0.name == "device" }) {
            guard let value = cloud.value, let id = UUID(uuidString: value) else { throw LinkError("账号设备标识无效。") }
            device = id
            claim = parts.queryItems?.first(where: { $0.name == "claim" })?.value
        }
        guard device != nil else { throw LinkError("请在电脑端打开「绑定设备」，扫描新的账号绑定码。") }
    }
    static func newKey() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }
}

// Decode keyframe-prefixed batches off the UI thread. Reference frames may
// already have been shown; they still need decoding for inter-frame prediction.
enum WindowVideoSample {
    // Match the original-quality encoder and the AVCC transport ceiling.
    static let maxEdge: Int32 = 4096
    static let maxUnitBytes = 1_500_000
    static func format(_ sets:[Data]) throws -> CMVideoFormatDescription {
        guard sets.count == 2, sets.allSatisfy({ !$0.isEmpty && $0.count < 4096 }) else { throw LinkError("视频参数无效。") }
        var description: CMVideoFormatDescription?
        let created = sets[0].withUnsafeBytes { sps in sets[1].withUnsafeBytes { pps in
            CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2,
                parameterSetPointers: [sps.bindMemory(to: UInt8.self).baseAddress!, pps.bindMemory(to: UInt8.self).baseAddress!],
                parameterSetSizes: sets.map(\.count), nalUnitHeaderLength: 4, formatDescriptionOut: &description)
        } }
        guard created == noErr, let description else { throw LinkError("视频格式无效。") }
        let size = CMVideoFormatDescriptionGetDimensions(description)
        guard size.width > 0, size.height > 0, max(size.width, size.height) <= maxEdge else { throw LinkError("视频尺寸无效。") }
        return description
    }
    static func make(_ bytes:Data, format:CMVideoFormatDescription, captured:Double) throws -> CMSampleBuffer {
        guard !bytes.isEmpty, bytes.count <= maxUnitBytes else {throw LinkError("视频帧不完整。")}
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes.count, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: bytes.count, flags: 0, blockBufferOut: &block) == noErr, let block else {
            throw LinkError("无法读取视频数据。")
        }
        let status = bytes.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count)
        }
        var sample: CMSampleBuffer?
        var size = bytes.count
        var timing = CMSampleTimingInfo(duration: .invalid,
            presentationTimeStamp: CMTime(seconds: captured, preferredTimescale: 60000), decodeTimeStamp: .invalid)
        guard status == noErr, CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
            sampleBufferOut: &sample) == noErr, let sample else { throw LinkError("无法读取视频帧。") }
        return sample
    }
}

actor WindowVideoDecoder {
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var parameters: [Data]?
    private let context = CIContext(options: [.cacheIntermediates: false])
    // VideoToolbox invokes the output handler before returning when asynchronous
    // decoding is disabled. The lock also covers the framework's callback thread.
    private final class Output: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer: CVPixelBuffer?
        var pixels: CVPixelBuffer? {
            get { lock.withLock { buffer } }
            set { lock.withLock { buffer = newValue } }
        }
    }

    func decode(_ frame: DesktopFrame, render: Bool) throws -> CGImage? {
        let pixels=try decodePixels(frame)
        guard render else{return nil}
        let image=CIImage(cvPixelBuffer:pixels)
        return context.createCGImage(image,from:image.extent)
    }
    func decodePixels(_ frame: DesktopFrame) throws -> CVPixelBuffer {
        if let sets = frame.avcParameterSets, sets != parameters { try configure(sets) }
        guard let session, let format, let bytes = frame.avcPayload else {
            throw LinkError("视频帧不完整。")
        }
        let sample = try WindowVideoSample.make(bytes, format: format, captured:frame.sampledAt ?? 0)
        let result = Output()
        let decoded = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, pixels, _, _ in
            if status == noErr { result.pixels = pixels }
        }
        guard decoded == noErr, let pixels = result.pixels else { throw LinkError("视频解码暂不可用。") }
        return pixels
    }

    private func configure(_ sets: [Data]) throws {
        let description = try WindowVideoSample.format(sets)
        var next: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: description, decoderSpecification: nil,
            imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &next) == noErr, let next else {
            throw LinkError("视频解码器未就绪。")
        }
        if let session { VTDecompressionSessionInvalidate(session) }
        // Prefer interactive decode latency when the selected decoder supports it.
        VTSessionSetProperty(next, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        format = description
        parameters = sets
        session = next
    }
}

/// Only compare *elapsed* times. This runs independently for each reader
/// and presentation loop. A stationary screen advances both clocks equally.
struct VideoDeliveryClock {
    private var anchor: (capture: Double, arrival: Double)?
    private var previous: Double?
    private var lateSince: Double?

    mutating func behind(capture: Double?, arrival: Double) -> Bool {
        guard let capture, capture.isFinite, arrival.isFinite else {
            self = Self()
            return false
        }
        defer { previous = capture }
        guard let base = anchor, let previous, capture > previous, arrival >= base.arrival else {
            anchor = (capture, arrival)
            lateSince = nil
            return false
        }
        let extra = (arrival - base.arrival) - (capture - base.capture)
        // Rebase on a faster path, a lasting latency change or clock drift.
        // Never keep doing catch-up reads indefinitely on a slower link.
        if extra <= 0 || arrival - (lateSince ?? arrival) >= 3 ||
           (lateSince == nil && extra < 0.12 && arrival - base.arrival >= 10) {
            anchor = (capture, arrival)
            lateSince = nil
        } else if extra >= 0.12 {
            if lateSince == nil { lateSince = arrival }
        } else if extra < 0.04 {
            lateSince = nil
        }
        return lateSince != nil
    }
}

/// Compare capture intervals, never the absolute clocks of two different devices.
struct RemoteFrameClock {
    private var lastCapture:Double?
    private var next=ContinuousClock.now
    mutating func deadline(for capture:Double)->ContinuousClock.Instant {
        let now=ContinuousClock.now
        if let previous=lastCapture, capture>previous, capture-previous<0.15 {
            next += .seconds(capture-previous)
            if next < now - .milliseconds(35) || next > now + .milliseconds(90) { next=now }
        }else {next=now}
        lastCapture=capture
        return next
    }
}
