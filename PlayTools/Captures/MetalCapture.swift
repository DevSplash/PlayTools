//
//  MetalCapture.swift
//  PlayTools
//

import Foundation
import Metal
import OSLog

private let logger = Logger(subsystem: "PlayTools", category: "MetalCapture")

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
}

enum MetalCaptureError: Error {
    case disabled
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

    func update(commandQueue: MTLCommandQueue) {
        os_unfair_lock_lock(lock)
        self.commandQueue = commandQueue
        os_unfair_lock_unlock(lock)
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
