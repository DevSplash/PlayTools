//
//  MetalFrameCapture.swift
//  PlayTools
//

import Foundation
import Metal
import OSLog
import QuartzCore

private let logger = Logger(subsystem: "PlayTools", category: "MetalCapture")
private let MIN_CAPTURE_DIMENSION = 64

private final class CaptureTimeoutBox: @unchecked Sendable {
    private let lock = os_unfair_lock_t.allocate(capacity: 1)
    private var task: Task<Void, Never>?

    init() {
        lock.initialize(to: .init())
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    func set(_ task: Task<Void, Never>) {
        os_unfair_lock_lock(lock)
        self.task = task
        os_unfair_lock_unlock(lock)
    }

    func cancel() {
        os_unfair_lock_lock(lock)
        let current = self.task
        self.task = nil
        os_unfair_lock_unlock(lock)
        current?.cancel()
    }
}

private struct BlitRequest: @unchecked Sendable {
    let drawable: any CAMetalDrawable
    let texture: any MTLTexture
    let bytesPerRow: Int
    let frameIndex: UInt64
    let buffer: MetalCaptureBuffer
    let continuation: CheckedContinuation<MetalCapture, any Error>
}

final class MetalFrameCapture: @unchecked Sendable {
    static let shared = MetalFrameCapture()

    private let state = MetalCaptureState()
    private let buffers = MetalCaptureBufferPool(capacity: 4)
    private let logLock = os_unfair_lock_t.allocate(capacity: 1)
    private var loggedFramebufferOnlyWarning = false
    private var loggedUnsupportedFormat: UInt?
    private var loggedFirstCapture = false

    private init() {
        logLock.initialize(to: .init())
    }

    deinit {
        logLock.deinitialize(count: 1)
        logLock.deallocate()
    }

    static let installation: Bool? = {
        guard PlaySettings.shared.maaTools, PlaySettings.shared.enableMetalCapture else {
            return nil
        }
        return shared.installHooks()
    }()

    func capture(timeout: TimeInterval = 1.5) async throws -> MetalCapture {
        switch Self.installation {
        case nil:
            throw MetalCaptureError.disabled
        case false:
            throw MetalCaptureError.unavailable
        case true:
            break
        }

        guard state.hasObservedMetalFrame else {
            throw MetalCaptureError.noFramesObserved
        }

        let requestID = state.nextRequestID()
        let timeoutNanos = UInt64(max(0.1, timeout) * 1_000_000_000)
        let timeoutBox = CaptureTimeoutBox()
        defer { timeoutBox.cancel() }

        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    state.register(requestID: requestID, continuation: continuation)
                    let task = Task.detached { [state] in
                        try? await Task.sleep(nanoseconds: timeoutNanos)
                        state.cancel(requestID: requestID, error: MetalCaptureError.timedOut)
                    }
                    timeoutBox.set(task)
                }
            } onCancel: {
                timeoutBox.cancel()
                state.cancel(requestID: requestID, error: CancellationError())
            }
        } catch MetalCaptureError.timedOut {
            // If zero frames were presented since our last capture, the surface is stationary.
            if let cached = state.stationaryFrame() {
                return cached
            }
            throw MetalCaptureError.timedOut
        }
    }

    private func installHooks() -> Bool {
        guard let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue(),
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let commandBufferClass = object_getClass(commandBuffer) else {
            logger.error("Failed to discover the Metal command-buffer class")
            return false
        }

        let commitCallback: PTMetalCommitCallback = { [weak self] commandBuffer, drawable in
            self?.observeCommit(commandBuffer, drawable: drawable)
        }
        let presentCallback: PTMetalDrawableCallback = { [weak self] drawable in
            self?.observePresent(drawable)
        }
        guard PTInstallMetalCaptureHooks(commandBufferClass, commitCallback, presentCallback) else {
            logger.error("Failed to install Metal capture hooks")
            return false
        }

        let bundleID = Bundle.main.bundleIdentifier ?? "unknown"
        let className = NSStringFromClass(commandBufferClass)
        logger.log(
            "Installed Metal capture hooks for \(bundleID, privacy: .public) on \(className, privacy: .public)"
        )
        return true
    }

    private func observeCommit(_ object: Any, drawable: Any?) {
        guard let commandBuffer = object as? MTLCommandBuffer else { return }
        state.update(commandQueue: commandBuffer.commandQueue)

        guard let metalDrawable = drawable as? CAMetalDrawable else { return }
        captureDrawable(metalDrawable, on: commandBuffer)
    }

    private func observePresent(_ object: Any) {
        guard let metalDrawable = object as? CAMetalDrawable else { return }
        captureDrawable(metalDrawable, on: nil)
    }

    private func captureDrawable(_ drawable: CAMetalDrawable,
                                 on existingCommandBuffer: MTLCommandBuffer?) {
        let texture = drawable.texture
        guard texture.sampleCount == 1,
              texture.width >= MIN_CAPTURE_DIMENSION,
              texture.height >= MIN_CAPTURE_DIMENSION,
              !drawable.layer.isHidden,
              drawable.layer.opacity > 0.01 else {
            return
        }

        guard let bytesPerPixel = MetalCapture.bytesPerPixel(for: texture.pixelFormat) else {
            logUnsupportedFormatOnce(texture.pixelFormat)
            return
        }
        guard !drawable.layer.framebufferOnly else {
            logFramebufferOnlyOnce()
            return
        }

        let frameIndex = state.recordPresentedFrame()
        guard state.hasPendingCapture else { return }
        guard let (cachedQueue, continuation) = state.take() else {
            return
        }

        let bytesPerRow = ((texture.width * bytesPerPixel + 255) / 256) * 256
        let length = bytesPerRow * texture.height
        guard let buffer = buffers.acquire(from: texture.device, length: length) else {
            continuation.resume(throwing: MetalCaptureError.unavailable)
            return
        }

        let request = BlitRequest(
            drawable: drawable,
            texture: texture,
            bytesPerRow: bytesPerRow,
            frameIndex: frameIndex,
            buffer: buffer,
            continuation: continuation
        )
        enqueueBlit(request, existingCommandBuffer: existingCommandBuffer, cachedQueue: cachedQueue)
    }

    private func enqueueBlit(_ request: BlitRequest,
                             existingCommandBuffer: MTLCommandBuffer?,
                             cachedQueue: MTLCommandQueue?) {
        if let commandBuffer = existingCommandBuffer,
           let encoder = commandBuffer.makeBlitCommandEncoder() {
            encodeCopy(for: request, using: encoder)
            commandBuffer.addCompletedHandler { [self] completed in
                self.finishCapture(completed: completed, request: request, source: "commit")
            }
            return
        }

        guard existingCommandBuffer == nil,
              let commandQueue = cachedQueue,
              let blitCommandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = blitCommandBuffer.makeBlitCommandEncoder() else {
            request.continuation.resume(throwing: MetalCaptureError.unavailable)
            return
        }

        encodeCopy(for: request, using: encoder)
        blitCommandBuffer.addCompletedHandler { [self] completed in
            self.finishCapture(completed: completed, request: request, source: "present")
        }
        blitCommandBuffer.commit()
    }

    private func encodeCopy(for request: BlitRequest, using encoder: any MTLBlitCommandEncoder) {
        let size = MTLSize(width: request.texture.width, height: request.texture.height, depth: 1)
        encoder.copy(
            from: request.texture,
            sourceSlice: 0,
            sourceLevel: 0,
            sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: size,
            to: request.buffer.buffer,
            destinationOffset: 0,
            destinationBytesPerRow: request.bytesPerRow,
            destinationBytesPerImage: 0
        )
        encoder.endEncoding()
    }

    private func finishCapture(completed: any MTLCommandBuffer,
                               request: BlitRequest,
                               source: String) {
        if let error = completed.error {
            request.continuation.resume(throwing: error)
            return
        }
        guard completed.status == .completed else {
            logger.error("Metal blit incomplete with status \(completed.status.rawValue)")
            request.continuation.resume(throwing: MetalCaptureError.unavailable)
            return
        }
        let width = request.texture.width
        let height = request.texture.height
        let pixelFormat = request.texture.pixelFormat
        let capture = MetalCapture(
            width: width,
            height: height,
            bytesPerRow: request.bytesPerRow,
            pixelFormat: pixelFormat,
            buffer: request.buffer
        )
        state.storeStationaryFrame(capture, frameIndex: request.frameIndex)
        logFirstCaptureOnce(width: width, height: height, pixelFormat: pixelFormat, source: source)
        request.continuation.resume(returning: capture)
    }

    private func logFramebufferOnlyOnce() {
        os_unfair_lock_lock(logLock)
        let shouldLog = !loggedFramebufferOnlyWarning
        loggedFramebufferOnlyWarning = true
        os_unfair_lock_unlock(logLock)
        if shouldLog {
            logger.error("Skipped Metal capture because CAMetalLayer.framebufferOnly is still true")
        }
    }

    private func logUnsupportedFormatOnce(_ format: MTLPixelFormat) {
        os_unfair_lock_lock(logLock)
        let shouldLog = loggedUnsupportedFormat != format.rawValue
        loggedUnsupportedFormat = format.rawValue
        os_unfair_lock_unlock(logLock)
        if shouldLog {
            logger.error("Skipped Metal capture for unsupported pixel format \(format.rawValue)")
        }
    }

    private func logFirstCaptureOnce(width: Int,
                                     height: Int,
                                     pixelFormat: MTLPixelFormat,
                                     source: String) {
        os_unfair_lock_lock(logLock)
        let shouldLog = !loggedFirstCapture
        loggedFirstCapture = true
        os_unfair_lock_unlock(logLock)
        if shouldLog {
            let formatRaw = pixelFormat.rawValue
            logger.log(
                "First Metal frame \(width)x\(height) format=\(formatRaw) via \(source, privacy: .public)"
            )
        }
    }
}
