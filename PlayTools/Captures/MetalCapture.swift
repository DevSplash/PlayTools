//
//  MetalCapture.swift
//  PlayTools
//

import Accelerate
import Foundation
import Metal
import OSLog

private let logger = Logger(subsystem: "PlayTools", category: "MetalCapture")

// swiftlint:disable file_length

final class MetalCapture: Sendable {
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let pixelFormat: MTLPixelFormat

    private let backingBuffer: MetalCaptureBuffer

    var buffer: any MTLBuffer {
        backingBuffer.buffer
    }

    init(width: Int,
         height: Int,
         bytesPerRow: Int,
         pixelFormat: MTLPixelFormat,
         buffer: MetalCaptureBuffer) {
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
        self.pixelFormat = pixelFormat
        self.backingBuffer = buffer
    }

    static func bytesPerPixel(for format: MTLPixelFormat) -> Int? {
        switch format {
        case .bgra8Unorm, .bgra8Unorm_srgb,
             .rgba8Unorm, .rgba8Unorm_srgb,
             .bgr10a2Unorm, .rgb10a2Unorm:
            return 4
        case .rgba16Float:
            return 8
        default:
            return nil
        }
    }

    func makeBGRData() -> Data? {
        let outLength = 3 * height * width
        let outBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: outLength)
        guard writeConvertedPixels(to: outBuffer, channels: 3, bgrOrder: true) else {
            outBuffer.deallocate()
            return nil
        }
        return Data(bytesNoCopy: outBuffer, count: outLength, deallocator: .custom { pointer, _ in
            pointer.deallocate()
        })
    }

    func makeRGBAData() -> Data? {
        let outLength = 4 * height * width
        let outBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: outLength)
        guard writeConvertedPixels(to: outBuffer, channels: 4, bgrOrder: false) else {
            outBuffer.deallocate()
            return nil
        }
        return Data(bytesNoCopy: outBuffer, count: outLength, deallocator: .custom { pointer, _ in
            pointer.deallocate()
        })
    }

    private func writeConvertedPixels(to dstPointer: UnsafeMutablePointer<UInt8>,
                                      channels: Int,
                                      bgrOrder: Bool) -> Bool {
        switch pixelFormat {
        case .bgra8Unorm, .bgra8Unorm_srgb, .rgba8Unorm, .rgba8Unorm_srgb:
            return convert8Bit(to: dstPointer, channels: channels, bgrOrder: bgrOrder)
        case .bgr10a2Unorm:
            convert10Bit(to: dstPointer, channels: channels, sourceIsBGR: true, dstIsBGR: bgrOrder)
            return true
        case .rgb10a2Unorm:
            convert10Bit(to: dstPointer, channels: channels, sourceIsBGR: false, dstIsBGR: bgrOrder)
            return true
        case .rgba16Float:
            convertRGBA16Float(to: dstPointer, channels: channels, dstIsBGR: bgrOrder)
            return true
        default:
            return false
        }
    }

    private func convert8Bit(to dstPointer: UnsafeMutablePointer<UInt8>,
                             channels: Int,
                             bgrOrder: Bool) -> Bool {
        var src = vImage_Buffer(
            data: buffer.contents(),
            height: vImagePixelCount(height),
            width: vImagePixelCount(width),
            rowBytes: bytesPerRow
        )
        var dst = vImage_Buffer(
            data: dstPointer,
            height: vImagePixelCount(height),
            width: vImagePixelCount(width),
            rowBytes: channels * width
        )

        let sourceIsBGR = pixelFormat == .bgra8Unorm || pixelFormat == .bgra8Unorm_srgb
        let result: vImage_Error
        if channels == 3 {
            if sourceIsBGR == bgrOrder {
                result = vImageConvert_RGBA8888toRGB888(&src, &dst, vImage_Flags(kvImageNoFlags))
            } else {
                result = vImageConvert_BGRA8888toRGB888(&src, &dst, vImage_Flags(kvImageNoFlags))
            }
        } else {
            let map: [UInt8] = sourceIsBGR == bgrOrder ? [0, 1, 2, 3] : [2, 1, 0, 3]
            result = vImagePermuteChannels_ARGB8888(&src, &dst, map, vImage_Flags(kvImageNoFlags))
        }

        if result != kvImageNoError {
            logger.error("Failed to convert 8-bit Metal frame: \(result)")
            return false
        }
        return true
    }

    private func convert10Bit(to dstPointer: UnsafeMutablePointer<UInt8>,
                              channels: Int,
                              sourceIsBGR: Bool,
                              dstIsBGR: Bool) {
        let base = buffer.contents()
        var dstOffset = 0
        for row in 0 ..< height {
            let rowPtr = base.advanced(by: row * bytesPerRow).assumingMemoryBound(to: UInt32.self)
            for col in 0 ..< width {
                let packed = rowPtr[col]
                let ch0 = UInt8(((packed & 0x3FF) * 255 + 511) / 1023)
                let ch1 = UInt8((((packed >> 10) & 0x3FF) * 255 + 511) / 1023)
                let ch2 = UInt8((((packed >> 20) & 0x3FF) * 255 + 511) / 1023)
                let red = sourceIsBGR ? ch2 : ch0
                let green = ch1
                let blue = sourceIsBGR ? ch0 : ch2
                if dstIsBGR {
                    dstPointer[dstOffset] = blue
                    dstPointer[dstOffset + 1] = green
                    dstPointer[dstOffset + 2] = red
                } else {
                    dstPointer[dstOffset] = red
                    dstPointer[dstOffset + 1] = green
                    dstPointer[dstOffset + 2] = blue
                }
                if channels == 4 {
                    dstPointer[dstOffset + 3] = 255
                }
                dstOffset += channels
            }
        }
    }

    private func convertRGBA16Float(to dstPointer: UnsafeMutablePointer<UInt8>,
                                    channels: Int,
                                    dstIsBGR: Bool) {
        let lut = HalfFloatSRGBLookup.table
        let base = buffer.contents()
        var dstOffset = 0
        lut.withUnsafeBufferPointer { table in
            for row in 0 ..< height {
                let rowPtr = base.advanced(by: row * bytesPerRow).assumingMemoryBound(to: UInt16.self)
                for col in 0 ..< width {
                    let pixelOffset = col * 4
                    let red = table[Int(rowPtr[pixelOffset])]
                    let green = table[Int(rowPtr[pixelOffset + 1])]
                    let blue = table[Int(rowPtr[pixelOffset + 2])]
                    if dstIsBGR {
                        dstPointer[dstOffset] = blue
                        dstPointer[dstOffset + 1] = green
                        dstPointer[dstOffset + 2] = red
                    } else {
                        dstPointer[dstOffset] = red
                        dstPointer[dstOffset + 1] = green
                        dstPointer[dstOffset + 2] = blue
                    }
                    if channels == 4 {
                        dstPointer[dstOffset + 3] = 255
                    }
                    dstOffset += channels
                }
            }
        }
    }
}

private enum HalfFloatSRGBLookup {
    static let table: [UInt8] = {
        var result = [UInt8](repeating: 0, count: 65536)
        for bits in 0 ..< 65536 {
            let sign = (bits >> 15) & 1
            if sign != 0 {
                result[bits] = 0
                continue
            }
            let exponent = (bits >> 10) & 0x1F
            let mantissa = bits & 0x3FF
            let linear: Double
            if exponent == 31 {
                linear = mantissa == 0 ? 1.0 : 0.0
            } else if exponent == 0 {
                linear = Double(mantissa) * pow(2.0, -24.0)
            } else {
                linear = (1.0 + Double(mantissa) / 1024.0) * pow(2.0, Double(exponent) - 15.0)
            }
            let clamped = min(max(linear, 0.0), 1.0)
            let srgb = clamped <= 0.0031308
                ? clamped * 12.92
                : 1.055 * pow(clamped, 1.0 / 2.4) - 0.055
            result[bits] = UInt8((srgb * 255.0).rounded())
        }
        return result
    }()
}

enum MetalCaptureError: Error {
    case disabled
    case noFramesObserved
    case outdated
    case timedOut
    case unavailable
}

final class MetalCaptureBuffer: @unchecked Sendable {
    let buffer: any MTLBuffer

    private weak var pool: MetalCaptureBufferPool?

    fileprivate init(_ buffer: any MTLBuffer, from pool: MetalCaptureBufferPool) {
        self.buffer = buffer
        self.pool = pool
    }

    deinit {
        pool?.release(buffer: buffer)
    }
}

final class MetalCaptureBufferPool: @unchecked Sendable {
    let capacity: Int

    private let lock = os_unfair_lock_t.allocate(capacity: 1)
    private var pool = [ObjectIdentifier: [any MTLBuffer]]()
    private var quotas = [ObjectIdentifier: Int]()

    init(capacity: Int) {
        self.capacity = capacity
        lock.initialize(to: .init())
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    fileprivate func release(buffer: any MTLBuffer) {
        let deviceID = ObjectIdentifier(buffer.device)
        os_unfair_lock_lock(lock)
        pool[deviceID, default: []].append(buffer)
        os_unfair_lock_unlock(lock)
    }

    private func makeBuffer(from device: MTLDevice, length: Int) -> MetalCaptureBuffer? {
        guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else {
            logger.error("Failed to allocate Metal capture buffer (\(length) bytes)")
            os_unfair_lock_lock(lock)
            quotas[ObjectIdentifier(device), default: 0] -= 1
            os_unfair_lock_unlock(lock)
            return nil
        }
        return .init(buffer, from: self)
    }

    private func allocateNewBuffer(from device: MTLDevice, length: Int) -> MetalCaptureBuffer? {
        let deviceID = ObjectIdentifier(device)
        os_unfair_lock_lock(lock)
        let quota = quotas[deviceID, default: 0]
        guard quota < capacity else {
            os_unfair_lock_unlock(lock)
            logger.error("Metal capture buffer pool exhausted for \(device.name, privacy: .public)")
            return nil
        }
        quotas[deviceID] = quota + 1
        os_unfair_lock_unlock(lock)
        return makeBuffer(from: device, length: length)
    }

    func acquire(from device: MTLDevice, length: Int) -> MetalCaptureBuffer? {
        let deviceID = ObjectIdentifier(device)
        os_unfair_lock_lock(lock)
        guard var buffers = pool[deviceID], !buffers.isEmpty else {
            os_unfair_lock_unlock(lock)
            return allocateNewBuffer(from: device, length: length)
        }
        let buffer = buffers.removeFirst()
        pool[deviceID] = buffers
        os_unfair_lock_unlock(lock)
        if buffer.length >= length {
            return .init(buffer, from: self)
        }
        return makeBuffer(from: device, length: length)
    }
}

final class MetalCaptureState: @unchecked Sendable {
    private var commandQueue: MTLCommandQueue?
    private var pendingID: UInt64 = 0
    private var cancelledID: UInt64 = 0
    private var continuation: CheckedContinuation<MetalCapture, any Error>?
    private var nextID: UInt64 = 1
    private var presentedFrameIndex: UInt64 = 0
    private var cachedFrameIndex: UInt64 = 0
    private var cachedCapture: MetalCapture?

    private let lock = os_unfair_lock_t.allocate(capacity: 1)

    init() {
        lock.initialize(to: .init())
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    var hasPendingCapture: Bool {
        os_unfair_lock_lock(lock)
        let pending = continuation != nil
        os_unfair_lock_unlock(lock)
        return pending
    }

    var hasObservedMetalFrame: Bool {
        os_unfair_lock_lock(lock)
        let observed = presentedFrameIndex > 0
        os_unfair_lock_unlock(lock)
        return observed
    }

    func update(commandQueue: MTLCommandQueue) {
        os_unfair_lock_lock(lock)
        self.commandQueue = commandQueue
        os_unfair_lock_unlock(lock)
    }

    func recordPresentedFrame() -> UInt64 {
        os_unfair_lock_lock(lock)
        presentedFrameIndex &+= 1
        if presentedFrameIndex == 0 {
            presentedFrameIndex = 1
        }
        let currentIndex = presentedFrameIndex
        let staleCapture = cachedCapture
        cachedCapture = nil
        os_unfair_lock_unlock(lock)
        _ = staleCapture
        return currentIndex
    }

    func storeStationaryFrame(_ capture: MetalCapture, frameIndex: UInt64) {
        os_unfair_lock_lock(lock)
        let previousCapture = cachedCapture
        if presentedFrameIndex == frameIndex {
            cachedFrameIndex = frameIndex
            cachedCapture = capture
        }
        os_unfair_lock_unlock(lock)
        _ = previousCapture
    }

    func stationaryFrame() -> MetalCapture? {
        os_unfair_lock_lock(lock)
        let capture = (cachedFrameIndex == presentedFrameIndex) ? cachedCapture : nil
        os_unfair_lock_unlock(lock)
        return capture
    }

    func nextRequestID() -> UInt64 {
        os_unfair_lock_lock(lock)
        let requestID = nextID
        nextID &+= 1
        if nextID == 0 {
            nextID = 1
        }
        os_unfair_lock_unlock(lock)
        return requestID
    }

    func register(requestID: UInt64, continuation: CheckedContinuation<MetalCapture, any Error>) {
        os_unfair_lock_lock(lock)
        if self.cancelledID == requestID {
            os_unfair_lock_unlock(lock)
            continuation.resume(throwing: CancellationError())
            return
        }
        let previous = self.continuation
        self.pendingID = requestID
        self.continuation = continuation
        os_unfair_lock_unlock(lock)
        previous?.resume(throwing: MetalCaptureError.outdated)
    }

    func cancel(requestID: UInt64, error: any Error) {
        os_unfair_lock_lock(lock)
        guard self.pendingID == requestID, let active = self.continuation else {
            if error is CancellationError {
                self.cancelledID = requestID
            }
            os_unfair_lock_unlock(lock)
            return
        }
        self.continuation = nil
        os_unfair_lock_unlock(lock)
        active.resume(throwing: error)
    }

    func take() -> (MTLCommandQueue?, CheckedContinuation<MetalCapture, any Error>)? {
        guard os_unfair_lock_trylock(lock) else {
            return nil
        }
        guard let active = self.continuation else {
            os_unfair_lock_unlock(lock)
            return nil
        }
        let queue = self.commandQueue
        self.continuation = nil
        os_unfair_lock_unlock(lock)
        return (queue, active)
    }
}

// swiftlint:enable file_length
