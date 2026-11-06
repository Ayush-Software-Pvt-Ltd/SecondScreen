import AppKit
import CoreImage
import CoreVideo
import Metal
import QuartzCore
import UniformTypeIdentifiers

/// Presentation result of one frame, for latency statistics and acknowledgements.
public struct PresentedFrame: Sendable {
    public let frameId: UInt64
    public let captureTimeNanos: UInt64
    public let presentedAtNanos: UInt64
}

/// Renders decoded 4:2:0 full-range BT.709 frames into a CAMetalLayer on a dedicated thread,
/// always showing the newest frame (older undisplayed frames are dropped).
public final class MetalRenderer: @unchecked Sendable {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let nearestSampler: MTLSamplerState
    private let linearSampler: MTLSamplerState
    private var textureCache: CVMetalTextureCache?
    private let layer: CAMetalLayer
    private let log = AppLog("Renderer")

    private let lock = NSLock()
    private var latest: DecodedFrame?
    private var lastShown: DecodedFrame?
    private var running = true
    private let signal = DispatchSemaphore(value: 0)
    private var thread: Thread?

    /// Called on the render thread after a frame was presented.
    public var onPresented: (@Sendable (PresentedFrame) -> Void)?

    public init?(layer: CAMetalLayer) {
        guard let device = layer.device ?? MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        self.layer = layer
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.maximumDrawableCount = 2
        layer.displaySyncEnabled = true
        layer.presentsWithTransaction = false
        layer.allowsNextDrawableTimeout = true
        layer.colorspace = CGColorSpace(name: CGColorSpace.displayP3)

        do {
            let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "streamVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "streamFragment")
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            AppLog("Renderer").error("Shader compilation failed: \(error)")
            return nil
        }
        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge
        samplerDescriptor.minFilter = .nearest
        samplerDescriptor.magFilter = .nearest
        guard let nearest = device.makeSamplerState(descriptor: samplerDescriptor) else { return nil }
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        guard let linear = device.makeSamplerState(descriptor: samplerDescriptor) else { return nil }
        nearestSampler = nearest
        linearSampler = linear
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)

        let thread = Thread { [weak self] in self?.renderLoop() }
        thread.name = "SecondScreen renderer"
        thread.qualityOfService = .userInteractive
        self.thread = thread
        thread.start()
    }

    public func setColorSpace(_ colorSpace: StreamColorSpace) {
        let name = colorSpace.cgColorSpaceName
        DispatchQueue.main.async { [layer] in
            layer.colorspace = CGColorSpace(name: name)
        }
    }

    /// Queues a frame for display (any thread).
    public func submit(_ frame: DecodedFrame) {
        lock.withLock { latest = frame }
        signal.signal()
    }

    /// Shows the last frame again, e.g. after the window changed size.
    public func redraw() {
        lock.withLock {
            if latest == nil { latest = lastShown }
        }
        signal.signal()
    }

    public func clear() {
        lock.withLock {
            latest = nil
            lastShown = nil
        }
    }

    public func stop() {
        lock.withLock { running = false }
        signal.signal()
    }

    private func renderLoop() {
        while true {
            signal.wait()
            let (frame, keepRunning) = lock.withLock { () -> (DecodedFrame?, Bool) in
                let frame = latest
                latest = nil
                return (frame, running)
            }
            guard keepRunning else { return }
            guard let frame else { continue }
            autoreleasepool { render(frame) }
        }
    }

    private func render(_ frame: DecodedFrame) {
        guard let cache = textureCache else { return }
        let buffer = frame.pixelBuffer
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        var lumaRef: CVMetalTexture?
        var chromaRef: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, buffer, nil, .r8Unorm, width, height, 0, &lumaRef)
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, buffer, nil, .rg8Unorm, width / 2, height / 2, 1, &chromaRef)
        guard let lumaRef, let chromaRef,
              let luma = CVMetalTextureGetTexture(lumaRef), let chroma = CVMetalTextureGetTexture(chromaRef) else { return }

        let drawableSize = layer.drawableSize
        guard drawableSize.width > 0, drawableSize.height > 0, let drawable = layer.nextDrawable() else { return }

        // Aspect fit; in the normal case the stream is exactly the drawable size and maps 1:1.
        let scale = min(drawableSize.width / CGFloat(width), drawableSize.height / CGFloat(height))
        let fittedWidth = CGFloat(width) * scale / drawableSize.width
        let fittedHeight = CGFloat(height) * scale / drawableSize.height
        var rect = SIMD4<Float>(Float(-fittedWidth), Float(-fittedHeight), Float(fittedWidth), Float(fittedHeight))
        let pixelExact = abs(scale - 1) < 0.0001

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store

        guard let commands = queue.makeCommandBuffer(), let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&rect, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
        encoder.setFragmentTexture(luma, index: 0)
        encoder.setFragmentTexture(chroma, index: 1)
        encoder.setFragmentSamplerState(pixelExact ? nearestSampler : linearSampler, index: 0)
        encoder.setFragmentSamplerState(linearSampler, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        let frameId = frame.frameId
        let capture = frame.captureTimeNanos
        let callback = onPresented
        drawable.addPresentedHandler { presented in
            let presentedTime = presented.presentedTime
            let nanos = presentedTime > 0 ? UInt64(presentedTime * 1_000_000_000) : MonotonicClock.nanoseconds()
            callback?(PresentedFrame(frameId: frameId, captureTimeNanos: capture, presentedAtNanos: nanos))
        }
        commands.present(drawable)
        commands.commit()
        lock.withLock { lastShown = frame }
    }

    /// Writes the most recently shown frame as a PNG (used by automated end-to-end tests).
    public func writeLastFrame(to url: URL) -> Bool {
        guard let frame = lock.withLock({ lastShown }) else { return false }
        let image = CIImage(cvPixelBuffer: frame.pixelBuffer)
        let context = CIContext()
        guard let cgImage = context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(destination, cgImage, nil)
        return CGImageDestinationFinalize(destination)
    }

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut streamVertex(uint vid [[vertex_id]], constant float4 &rect [[buffer(0)]]) {
        float2 positions[4] = { float2(rect.x, rect.y), float2(rect.z, rect.y), float2(rect.x, rect.w), float2(rect.z, rect.w) };
        float2 uvs[4] = { float2(0.0, 1.0), float2(1.0, 1.0), float2(0.0, 0.0), float2(1.0, 0.0) };
        VertexOut out;
        out.position = float4(positions[vid], 0.0, 1.0);
        out.uv = uvs[vid];
        return out;
    }

    // Full-range BT.709 YCbCr to RGB. The output stays gamma-encoded; the layer's color space describes it.
    fragment float4 streamFragment(VertexOut in [[stage_in]],
                                   texture2d<float> luma [[texture(0)]],
                                   texture2d<float> chroma [[texture(1)]],
                                   sampler lumaSampler [[sampler(0)]],
                                   sampler chromaSampler [[sampler(1)]]) {
        float y = luma.sample(lumaSampler, in.uv).r;
        float2 c = chroma.sample(chromaSampler, in.uv).rg - float2(0.5);
        float3 rgb = float3(y + 1.5748 * c.y,
                            y - 0.18733 * c.x - 0.46812 * c.y,
                            y + 1.8556 * c.x);
        return float4(saturate(rgb), 1.0);
    }
    """
}

/// Layer-backed view hosting the CAMetalLayer the renderer draws into.
public final class StreamView: NSView {
    public let metalLayer = CAMetalLayer()
    public var onDrawableSizeChange: ((CGSize) -> Void)?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override func makeBackingLayer() -> CALayer {
        metalLayer.backgroundColor = NSColor.black.cgColor
        return metalLayer
    }

    public override var isOpaque: Bool { true }

    public override func layout() {
        super.layout()
        updateDrawableSize()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        guard size.width > 0, size.height > 0, metalLayer.drawableSize != size else { return }
        metalLayer.drawableSize = size
        onDrawableSizeChange?(size)
    }
}
