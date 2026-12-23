import AppKit
import CoreMedia
@preconcurrency import ScreenCaptureKit
import VideoToolbox

struct Quality {
    let id: String
    let maxWidth: Int
    let fps: Int
    let maxBitrate: Double

    static let all: [String: Quality] = [
        "sharp": Quality(id: "sharp", maxWidth: 4096, fps: 60, maxBitrate: 30_000_000),
        "balanced": Quality(id: "balanced", maxWidth: 1920, fps: 60, maxBitrate: 14_000_000),
        "saver": Quality(id: "saver", maxWidth: 1280, fps: 30, maxBitrate: 3_000_000),
    ]
}

/// Quay màn hình -> nén H.264 bằng phần cứng -> đẩy gói tin ra ngoài.
///
/// Chống dồn hình: khung nào không kịp gửi thì bỏ TRƯỚC khi nén, nên luồng H.264
/// không bao giờ đứt tham chiếu và người xem luôn thấy khung mới nhất.
/// Mọi trạng thái chỉ được đụng tới trên `q`.
final class Streamer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    var onVideo: ((Data) -> Void)?
    var onEvent: (([String: Any]) -> Void)?

    private let q = DispatchQueue(label: "meoremote.media", qos: .userInteractive)
    private var generation = 0
    private var active = false
    private var paused = false
    private var quality = Quality.all["balanced"]!
    private var displayID = CGMainDisplayID()

    private var stream: SCStream?
    private var encoder: VTCompressionSession?
    private var pending: CVPixelBuffer?
    private var last: CVPixelBuffer?
    private var needKey = true
    private var sentConfig: Data?
    private var ptsCounter: Int64 = 0

    // Điều khiển luồng
    private var seq: UInt32 = 0
    private var encoding = 0
    private var sentAt: [UInt32: (t: Double, bytes: Int)] = [:]
    private var rttSamples: [(t: Double, rtt: Double)] = []
    private var baseRTT = 0.05
    private static let maxQueueDelay = 0.06
    private var windowDelays: [Double] = []
    private var windowSent = 0
    private var windowAcked = 0
    private var windowStart = 0.0
    private var decoderBusy = false
    private var bitrate = 8_000_000.0

    private var tick: DispatchSourceTimer?
    private var lastEncodeAt = 0.0
    private var refinesLeft = 0

    private var now: Double { CACurrentMediaTime() }

    // MARK: API công khai

    /// `rtt`: độ trễ thật của đường truyền, đo bằng gói rỗng trước khi có video chiếm đường.
    func start(display: CGDirectDisplayID, quality: Quality, rtt: Double? = nil) {
        q.async {
            if let rtt {
                self.baseRTT = rtt
                self.bitrate = rtt < 0.015 ? 10_000_000 : 3_000_000
            }
            self.displayID = display
            self.quality = quality
            self.bitrate = min(self.bitrate, quality.maxBitrate)
            self.active = true
            self.paused = false
            self.restart()
        }
    }

    func stop() {
        q.async {
            self.active = false
            self.teardown()
        }
    }

    func requestKeyframe() {
        q.async {
            self.needKey = true
            if self.pending == nil { self.pending = self.last }
            self.pump()
        }
    }

    func setPaused(_ value: Bool) {
        q.async {
            guard self.paused != value else { return }
            self.paused = value
            if !value {
                self.sentAt.removeAll()
                self.needKey = true
                if self.pending == nil { self.pending = self.last }
                self.pump()
            }
        }
    }

    func ack(seq: UInt32, decodeQueue: Int) {
        q.async {
            guard let sent = self.sentAt.removeValue(forKey: seq) else { return }
            let now = self.now, rtt = now - sent.t
            self.windowAcked += sent.bytes
            if rtt < self.baseRTT { self.baseRTT = rtt }
            // Đổi mạng (wifi sang 4G) thì độ trễ gốc tăng thật: cập nhật theo mức thấp nhất mỗi 60 giây.
            self.rttSamples.append((now, rtt))
            if let first = self.rttSamples.first, now - first.t > 60 {
                self.baseRTT = min(self.rttSamples.map(\.rtt).min() ?? rtt, self.baseRTT * 2 + 0.02)
                self.rttSamples.removeAll(keepingCapacity: true)
            }
            self.windowDelays.append(rtt - self.baseRTT)
            self.decoderBusy = decodeQueue > 4
            self.pump()
        }
    }

    // MARK: Vòng đời

    private func teardown() {
        generation += 1
        tick?.cancel(); tick = nil
        if let s = stream { s.stopCapture { _ in } }
        stream = nil
        if let e = encoder { VTCompressionSessionInvalidate(e) }
        encoder = nil
        pending = nil; last = nil
        encoding = 0
        sentAt.removeAll(); rttSamples.removeAll(); windowDelays.removeAll()
        sentConfig = nil
        needKey = true
    }

    private func restart() {
        teardown()
        let gen = generation
        let wanted = displayID
        let quality = self.quality
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first(where: { $0.displayID == wanted }) ?? content.displays.first else {
                    throw NSError(domain: "MeoRemote", code: 1, userInfo: [NSLocalizedDescriptionKey: "Không tìm thấy màn hình"])
                }
                let mode = CGDisplayCopyDisplayMode(display.displayID)
                let pw = mode?.pixelWidth ?? display.width
                let ph = mode?.pixelHeight ?? display.height
                let scale = min(1, Double(quality.maxWidth) / Double(pw))
                let w = Int(Double(pw) * scale) & ~1
                let h = Int(Double(ph) * scale) & ~1

                let cfg = SCStreamConfiguration()
                cfg.width = w
                cfg.height = h
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(quality.fps))
                cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                cfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
                cfg.colorSpaceName = CGColorSpace.itur_709
                cfg.queueDepth = 6
                // Con trỏ do trình duyệt tự vẽ nên không bị trễ theo video.
                cfg.showsCursor = false

                let filter = SCContentFilter(display: display, excludingWindows: [])
                let s = SCStream(filter: filter, configuration: cfg, delegate: self)
                try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.q)
                try await s.startCapture()
                self.q.async {
                    guard self.active, gen == self.generation else { s.stopCapture { _ in }; return }
                    self.stream = s
                    self.displayID = display.displayID
                    self.encoder = self.makeEncoder(width: w, height: h)
                    self.startTick()
                    if self.encoder == nil {
                        self.onEvent?(["t": "err", "m": "Không mở được bộ nén video của máy"])
                    }
                    self.pump()
                }
            } catch {
                self.q.async { self.captureFailed(error, gen: gen) }
            }
        }
    }

    private func captureFailed(_ error: Error, gen: Int) {
        guard active, gen == generation else { return }
        let denied = !CGPreflightScreenCaptureAccess()
        onEvent?(["t": "err", "m": denied
            ? "Máy Mac chưa cấp quyền Screen Recording cho MeoRemote"
            : "Không quay được màn hình: \(error.localizedDescription)"])
        q.asyncAfter(deadline: .now() + 2) {
            guard self.active, gen == self.generation else { return }
            self.restart()
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        q.async {
            guard self.stream === stream else { return }
            self.captureFailed(error, gen: self.generation)
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, active,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        pending = pb
        last = pb
        refinesLeft = 4
        pump()
    }

    // MARK: Nén

    private func makeEncoder(width: Int, height: Int) -> VTCompressionSession? {
        let spec: [CFString: Any] = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true]
        var s: VTCompressionSession?
        var status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_H264, encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        if status != noErr {
            status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        }
        guard status == noErr, let s else { return nil }
        func set(_ k: CFString, _ v: Any) { VTSessionSetProperty(s, key: k, value: v as CFTypeRef) }
        set(kVTCompressionPropertyKey_RealTime, true)
        set(kVTCompressionPropertyKey_AllowFrameReordering, false)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, quality.fps)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, 36_000)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 600)
        set(kVTCompressionPropertyKey_AverageBitRate, Int(bitrate))
        set(kVTCompressionPropertyKey_ColorPrimaries, kCMFormatDescriptionColorPrimaries_ITU_R_709_2)
        set(kVTCompressionPropertyKey_TransferFunction, kCMFormatDescriptionTransferFunction_ITU_R_709_2)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2)
        VTCompressionSessionPrepareToEncodeFrames(s)
        return s
    }

    /// Khung cũ nhất chưa được xác nhận mà chờ lâu hơn độ trễ gốc nghĩa là mạng đang dồn: ngừng gửi thêm.
    private var congested: Bool {
        guard let oldest = sentAt.values.map(\.t).min() else { return false }
        return decoderBusy || sentAt.count > 60 || now - oldest > baseRTT + Self.maxQueueDelay
    }

    private func pump() {
        guard active, !paused, let enc = encoder, let pb = pending else { return }
        guard encoding < 2, !congested else { return }
        pending = nil
        let key = needKey
        needKey = false
        encoding += 1
        lastEncodeAt = now
        ptsCounter += 1
        let gen = generation
        let props: CFDictionary? = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let status = VTCompressionSessionEncodeFrame(enc, imageBuffer: pb,
            presentationTimeStamp: CMTime(value: Int64(now * 90_000), timescale: 90_000), duration: .invalid,
            frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sample in
                guard let self else { return }
                self.q.async { self.encoded(status: status, sample: sample, wantedKey: key, gen: gen) }
            }
        if status != noErr {
            encoding -= 1
            needKey = needKey || key
        }
    }

    private func encoded(status: OSStatus, sample: CMSampleBuffer?, wantedKey: Bool, gen: Int) {
        guard gen == generation else { return }
        encoding = max(0, encoding - 1)
        guard status == noErr, let sample, CMSampleBufferDataIsReady(sample),
              let block = CMSampleBufferGetDataBuffer(sample) else {
            needKey = needKey || wantedKey
            pump()
            return
        }
        let att = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]])?.first
        let isKey = !((att?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
        if isKey, let desc = CMSampleBufferGetFormatDescription(sample) { sendConfigIfNeeded(desc) }

        let len = CMBlockBufferGetDataLength(block)
        seq &+= 1
        var packet = Data(count: 6 + len)
        let current = seq
        packet.withUnsafeMutableBytes { p in
            p[0] = 1
            p[1] = isKey ? 1 : 0
            p.storeBytes(of: current.bigEndian, toByteOffset: 2, as: UInt32.self)
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: len, destination: p.baseAddress! + 6)
        }
        sentAt[current] = (now, packet.count)
        windowSent += packet.count
        onVideo?(packet)
        pump()
    }

    private func sendConfigIfNeeded(_ desc: CMFormatDescription) {
        guard let atoms = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
              let avcc = atoms["avcC"] as? Data, avcc.count > 4, avcc != sentConfig else { return }
        sentConfig = avcc
        let dim = CMVideoFormatDescriptionGetDimensions(desc)
        let b = [UInt8](avcc)
        onEvent?(["t": "cfg", "codec": String(format: "avc1.%02x%02x%02x", b[1], b[2], b[3]),
                  "desc": avcc.base64EncodedString(), "w": Int(dim.width), "h": Int(dim.height),
                  "display": Int(displayID), "quality": quality.id])
    }

    // MARK: Tự chỉnh bitrate theo mạng + làm nét khi màn hình đứng yên

    private func startTick() {
        windowStart = now; windowSent = 0; windowAcked = 0
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 0.1, repeating: 0.1)
        t.setEventHandler { [weak self] in self?.onTick() }
        t.resume()
        tick = t
    }

    private func onTick() {
        let t = now
        if t - windowStart >= 0.5 { adapt(elapsed: t - windowStart); windowStart = t }
        if pending == nil, refinesLeft > 0, t - lastEncodeAt > 0.1, sentAt.isEmpty, let l = last {
            refinesLeft -= 1
            pending = l
        }
        pump()
    }

    private func adapt(elapsed: Double) {
        defer { windowSent = 0; windowAcked = 0; windowDelays.removeAll() }
        guard let enc = encoder, !windowDelays.isEmpty else { return }
        let sorted = windowDelays.sorted()
        let delay = sorted[sorted.count / 2]
        let used = Double(windowSent) * 8 / elapsed, delivered = Double(windowAcked) * 8 / elapsed
        var next = bitrate
        if delay > 0.09 || decoderBusy {
            // Mạng chở được bao nhiêu thì hạ xuống dưới mức đó một chút.
            next = max(400_000, min(bitrate, max(delivered * 0.85, bitrate * 0.5)))
        } else if delay < 0.035, used > bitrate * 0.5 {
            next = min(quality.maxBitrate, bitrate * 1.12)
        }
        if abs(next - bitrate) > bitrate * 0.02 {
            bitrate = next
            VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_AverageBitRate, value: Int(next) as CFNumber)
        }
    }
}
