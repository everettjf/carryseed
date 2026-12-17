// SPDX-License-Identifier: GPL-3.0-or-later

import AVFoundation
import VideoToolbox

// Wire format shared with CameraLink.java and guest/camera/provider.m.
private let width = 1280, height = 720
private let nv12 = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

private func writeCamera(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { bytes in
        var offset = 0
        while offset < bytes.count {
            let n = Darwin.send(fd, bytes.baseAddress! + offset, bytes.count - offset, 0)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { return false }
            offset += n
        }
        return true
    }
}

final class CameraLink: @unchecked Sendable {
    private let device: Device
    private var videoPath: String?
    private var selection: Source

    @MainActor init(device: Device) {
        self.device = device
        selection = Self.source(device)
        videoPath = device.string(forKey: "CameraVideoPath")
    }
    enum Source: String, CaseIterable { case mac, video, none }
    static var available: Bool { AVCaptureDevice.default(for: .video) != nil }
    @MainActor static func source(_ device: Device) -> Source {
        let saved = device.string(forKey: "CameraSource").flatMap(Source.init)
        if let saved, saved != .mac { return saved }
        return available ? .mac : .none
    }

    private let socketQueue = DispatchQueue(label: "camera.socket")
    private let sender = DispatchQueue(label: "camera.send")
    // All capture state is confined to this queue, including source changes.
    private let frames = DispatchQueue(label: "camera.frames")
    private var fd: Int32 = -1
    private var input: CameraInput?
    private var sending = false
    private var shutter = false
    private var lastFrame: UInt64 = 0
    // Reused across frames so 30 fps camera capture does not churn ~41 MB/s of heap Data buffers.
    private var packet = Data(count: 9 + width * height * 3 / 2)

    @MainActor func choose(_ source: Source, movie: URL? = nil) {
        if let movie { device.set(movie.path, forKey: "CameraVideoPath") }
        device.set(source.rawValue, forKey: "CameraSource")
        let selection = Self.source(device)
        let path = device.string(forKey: "CameraVideoPath")
        frames.async {
            self.selection = selection
            self.videoPath = path
            self.reload()
        }
    }

    func start(port: UInt16) {
        socketQueue.async { [weak self] in
            while let self {
                if let socket = connectLoopback(port) {
                    let opened = self.serve(socket)
                    close(socket)
                    if opened { continue }
                }
                Thread.sleep(forTimeInterval: 1)
            }
        }
    }

    private func serve(_ socket: Int32) -> Bool {
        var mode: UInt8 = 0
        guard readExactly(socket, into: &mode, count: 1), (5...7).contains(mode) else { return false }
        var header = Data()
        for value in [width, height, width, height] { appendLE(UInt32(value), to: &header) }
        guard writeCamera(socket, header) else { return false }
        frames.async {
            self.fd = socket
            self.shutter = false
            self.lastFrame = 0
            self.reload()
        }
        while readExactly(socket, into: &mode, count: 1), mode == 1 {
            frames.sync { shutter = true }
        }
        // Interrupt a blocked write and retire it before the descriptor can be reused.
        shutdown(socket, SHUT_RDWR)
        frames.sync {
            fd = -1
            input?.stop()
            input = nil
        }
        sender.sync {}
        return true
    }

    private func reload() {
        input?.stop()
        input = nil
        guard fd >= 0 else { return }
        let next = CameraInput(queue: frames)
        next.deliver = { [weak self] pixel in self?.send(pixel) }
        input = next
        switch selection {
        case .mac: next.openCamera()
        case .video:
            if let path = videoPath {
                next.play(URL(fileURLWithPath: path))
            }
        case .none: break
        }
    }

    private func send(_ pixel: CVPixelBuffer) {
        // D27 advertises 30 fps. Allow a little scheduling jitter at that rate.
        let now = DispatchTime.now().uptimeNanoseconds
        guard !sending, shutter || now - lastFrame >= 30_000_000,
              let image = input?.scaled(pixel),
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        // Pack header + tightly packed Y and interleaved CbCr into the reused buffer.
        // Fast-path a single whole-plane memcpy whenever the pixel buffer has no row padding.
        let ok = packet.withUnsafeMutableBytes { raw -> Bool in
            guard let dst = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            dst[0] = shutter ? 1 : 0
            var ts = Int64(now).littleEndian
            memcpy(dst + 1, &ts, 8)
            var outOffset = 9
            for plane in 0...1 {
                guard let base = CVPixelBufferGetBaseAddressOfPlane(image, plane) else { return false }
                let stride = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
                let rows = height >> plane
                if stride == width {
                    let bytes = rows * width
                    memcpy(dst + outOffset, base, bytes)
                    outOffset += bytes
                } else {
                    for row in 0..<rows {
                        memcpy(dst + outOffset, base + row * stride, width)
                        outOffset += width
                    }
                }
            }
            return true
        }
        guard ok else { return }
        shutter = false
        lastFrame = now
        sending = true
        let fd = self.fd
        sender.async {
            if !writeCamera(fd, self.packet) { shutdown(fd, SHUT_RDWR) }
            self.frames.async { self.sending = false }
        }
    }
}

private final class CameraInput: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue: DispatchQueue
    private var session: AVCaptureSession?
    private var movie: Task<Void, Never>?
    private var rotator: VTPixelRotationSession?
    private var turned: CVPixelBuffer?
    private var transfer: VTPixelTransferSession?
    private var buffer: CVPixelBuffer?
    var deliver: ((CVPixelBuffer) -> Void)?

    init(queue: DispatchQueue) { self.queue = queue }

    func stop() {
        deliver = nil
        movie?.cancel()
        session?.stopRunning()
    }

    func openCamera() {
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            guard granted else { return }
            self?.queue.async { [weak self] in self?.capture() }
        }
    }

    private func capture() {
        guard deliver != nil, let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device) else { return }
        let capture = AVCaptureSession()
        guard capture.canAddInput(input) else { return }
        capture.addInput(input)
        if capture.canSetSessionPreset(.hd1280x720) { capture.sessionPreset = .hd1280x720 }
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard capture.canAddOutput(output) else { return }
        capture.addOutput(output)
        if output.availableVideoPixelFormatTypes.contains(nv12) {
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: nv12]
        }
        session = capture
        capture.startRunning()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        if let image = sampleBuffer.imageBuffer { deliver?(image) }
    }

    // The phone's sensors lie on their side, and iOS turns what each sees a quarter clockwise to
    // show it upright (and mirrors the front camera's). So an upright picture is sent turned a
    // quarter the other way, as such a sensor sees it.
    private func turn(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetHeight(source), h = CVPixelBufferGetWidth(source)
        if let turned, CVPixelBufferGetWidth(turned) != w || CVPixelBufferGetHeight(turned) != h { self.turned = nil }
        if rotator == nil {
            guard VTPixelRotationSessionCreate(nil, &rotator) == noErr,
                  let rotator,
                  VTSessionSetProperty(rotator, key: kVTPixelRotationPropertyKey_Rotation, value: kVTRotation_CCW90) == noErr
            else { return nil }
        }
        if turned == nil {
            guard CVPixelBufferCreate(nil, w, h, nv12, nil, &turned) == kCVReturnSuccess else { return nil }
        }
        guard let rotator, let turned,
              VTPixelRotationSessionRotateImage(rotator, source, turned) == noErr else { return nil }
        return turned
    }

    func scaled(_ upright: CVPixelBuffer) -> CVPixelBuffer? {
        guard let source = turn(upright) else { return nil }
        if transfer == nil {
            guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer) == noErr,
                  let transfer,
                  VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_ScalingMode,
                                       value: kVTScalingMode_Trim) == noErr,
                  CVPixelBufferCreate(nil, width, height, nv12, nil, &buffer) == noErr else { return nil }
        }
        guard let transfer, let buffer,
              VTPixelTransferSessionTransferImage(transfer, from: source, to: buffer) == noErr else { return nil }
        return buffer
    }

    func play(_ url: URL) {
        movie = Task.detached { [weak self, queue] in
            do {
                let asset = AVURLAsset(url: url)
                guard let track = try await asset.loadTracks(withMediaType: .video).first else { return }
                // Phone movies often store portrait orientation as a track transform.
                let transform = try await track.load(.preferredTransform)
                let composition = transform.isIdentity ? nil :
                    try await AVVideoComposition.videoComposition(withPropertiesOf: asset)
                let clock = ContinuousClock()
                while !Task.isCancelled {
                    let reader = try AVAssetReader(asset: asset)
                    let settings = [kCVPixelBufferPixelFormatTypeKey as String: nv12]
                    let output: AVAssetReaderOutput
                    if let composition {
                        let oriented = AVAssetReaderVideoCompositionOutput(videoTracks: [track], videoSettings: settings)
                        oriented.videoComposition = composition
                        output = oriented
                    } else {
                        output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
                    }
                    output.alwaysCopiesSampleData = false
                    guard reader.canAdd(output) else { return }
                    reader.add(output)
                    guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
                    defer { reader.cancelReading() }
                    var origin: ContinuousClock.Instant?
                    var end = clock.now
                    while !Task.isCancelled, let sample = output.copyNextSampleBuffer() {
                        let pts = sample.presentationTimeStamp.seconds
                        guard pts.isFinite, let pixel = sample.imageBuffer else { continue }
                        // Anchor the first decoded frame after any decoder startup delay.
                        let base = origin ?? clock.now - .seconds(pts)
                        origin = base
                        let due = base + .seconds(pts)
                        let duration = sample.duration.seconds
                        end = due + .seconds(duration.isFinite && duration > 0 ? duration : 1 / 30)
                        if clock.now > due + .milliseconds(100) { continue }
                        try await clock.sleep(until: due)
                        queue.sync { self?.deliver?(pixel) }
                    }
                    try Task.checkCancellation()
                    guard origin != nil, reader.status == .completed else {
                        throw reader.error ?? CocoaError(.fileReadCorruptFile)
                    }
                    try await clock.sleep(until: end)
                }
            } catch is CancellationError {
                return
            } catch {
                NSLog("Camera movie: %@", error.localizedDescription)
            }
        }
    }
}
