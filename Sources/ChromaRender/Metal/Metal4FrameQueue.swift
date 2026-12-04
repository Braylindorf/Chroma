import Foundation
import Metal
import Synchronization

/// CPU time spent updating residency for one measured submission.
public struct ResidencyTiming: Sendable {
    public internal(set) var additions: UInt64 = 0
    public internal(set) var addNanoseconds: UInt64 = 0
    public internal(set) var submitNanoseconds: UInt64 = 0
    public internal(set) var recycleNanoseconds: UInt64 = 0
    public internal(set) var registrations: UInt64 = 0
    public internal(set) var registrationNanoseconds: UInt64 = 0
    public internal(set) var evictionNanoseconds: UInt64 = 0

    mutating func add(_ other: Self) {
        additions += other.additions
        addNanoseconds += other.addNanoseconds
        submitNanoseconds += other.submitNanoseconds
        recycleNanoseconds += other.recycleNanoseconds
        registrations += other.registrations
        registrationNanoseconds += other.registrationNanoseconds
        evictionNanoseconds += other.evictionNanoseconds
    }
}

/// One queue for display producers and consumers, with a bounded pool of completed encoding slots.
final class Metal4FrameQueue: @unchecked Sendable {
    private let queue: any MTL4CommandQueue
    let persistentResidency: Metal4Residency?
    let displayHeaps: DisplayHeapPool?
    private let slots = Mutex<[Slot]>([])
    private let submissions = NSLock()

    init?(device: any MTLDevice) {
        guard device.supportsFamily(.metal4), let queue = device.makeMTL4CommandQueue() else { return nil }
        self.queue = queue
        let environment = ProcessInfo.processInfo.environment
        let perFrame = environment["CHROMA_METAL_RESIDENCY"] == "frame"
        if !perFrame, let residency = try? Metal4Residency(device: device) {
            queue.addResidencySet(residency.set)
            persistentResidency = residency
            displayHeaps = environment["CHROMA_METAL_HEAPS"] == "off" ? nil : DisplayHeapPool(device: device, residency: residency)
        } else {
            persistentResidency = nil
            displayHeaps = nil
        }
    }

    func makeFrame(measureResidency: Bool) throws -> Metal4Frame {
        let slot = try slots.withLock { $0.popLast() } ?? Slot(device: queue.device, persistentResidency: persistentResidency,
                                                              displayHeaps: displayHeaps)
        slot.residencyTiming = measureResidency ? ResidencyTiming() : nil
        return Metal4Frame(queue: self, slot: slot)
    }

    /// The initial coarse composite can use the tracked queue while its many
    /// source tiles are cold. Display commands read its results after the signal.
    func commitBootstrap(_ command: any MTLCommandBuffer, signal: any MTLSharedEvent) {
        command.encodeSignalEvent(signal, value: 1)
        command.addCompletedHandler { completed in
            if completed.status == .error { signal.signaledValue = 1 }
        }
        submissions.lock()
        defer { submissions.unlock() }
        command.commit()
        queue.waitForEvent(signal, value: 1)
    }

    fileprivate func recycle(_ slot: Slot) -> ResidencyTiming? {
        let timing = slot.reset()
        slots.withLock {
            if $0.count < 4 { $0.append(slot) }
        }
        displayHeaps?.scheduleTrim()
        return timing
    }

    fileprivate func submit(_ slot: Slot, drawables: [any MTLDrawable], measureResidency: Bool,
                            completed: @escaping @Sendable (FrameCompletion) -> Void) -> UInt64 {
        let bytes = slot.commitResidency(reportBytes: measureResidency)
        slot.command.endCommandBuffer()
        // A canvas transaction must stay together when the preparation worker or
        // a second canvas submits to the same queue.
        submissions.lock()
        defer { submissions.unlock() }
        // Metal consumes the previous handlers at commit. Serialize registration
        // with submission even if the driver delivers feedback before commit returns.
        let options = slot.options
        options.addFeedbackHandler { feedback in
            completed(FrameCompletion(error: feedback.error, start: feedback.gpuStartTime, end: feedback.gpuEndTime))
        }
        for drawable in drawables { queue.waitForDrawable(drawable) }
        queue.commit([slot.command], options: options)
        for drawable in drawables {
            queue.signalDrawable(drawable)
            drawable.present()
        }
        return bytes
    }

    func purgeIdleSlots() {
        let idle = slots.withLock { slots in
            let idle = slots
            slots.removeAll()
            return idle
        }
        withExtendedLifetime(idle) {}
        displayHeaps?.purgeUnused()
    }

    final class Slot: @unchecked Sendable {
        let command: any MTL4CommandBuffer
        let allocator: any MTL4CommandAllocator
        let arguments: any MTL4ArgumentTable
        let residency: any MTLResidencySet
        let options = MTL4CommitOptions()
        let renderPass = MTL4RenderPassDescriptor()
        var residencyTiming: ResidencyTiming?
        private let device: any MTLDevice
        private let persistentResidency: Metal4Residency?
        private let displayHeaps: DisplayHeapPool?
        private var leases: [Metal4Residency.Lease] = []
        private var directLeases: [Metal4Residency.Lease] = []
        private var heapResources: [any MTLResource] = []
        private var transient: [any MTLAllocation] = []
        private var resources: [ObjectIdentifier: any MTLResource] = [:]
        private static let bufferBindingCount = 7
        private var boundTextures = Array<ObjectIdentifier?>(repeating: nil, count: 8)
        private var boundBuffers = Array(repeating: UInt64(0), count: Slot.bufferBindingCount)
        private struct ConstantPage {
            let buffer: any MTLBuffer
            let residency: Metal4Residency.Lease?
            let length: Int
            let contents: UnsafeMutableRawPointer
            let address: UInt64
            let heapBacked: Bool

            init(_ buffer: any MTLBuffer, persistent: Metal4Residency?) {
                self.buffer = buffer
                heapBacked = buffer.heap != nil
                residency = heapBacked ? nil : persistent?.register(buffer)
                length = buffer.length
                contents = buffer.contents()
                address = buffer.gpuAddress
            }
        }

        private var constants: [ConstantPage] = []
        private var constantPage = 0
        private var offset = 0
        private static let pageSize = 64 * 1024

        init(device: any MTLDevice, persistentResidency: Metal4Residency?, displayHeaps: DisplayHeapPool?) throws {
            let table = MTL4ArgumentTableDescriptor()
            // Maximum slots used by the display shaders (including layer styles).
            table.maxBufferBindCount = Self.bufferBindingCount
            table.maxTextureBindCount = 8
            table.initializeBindings = true
            let set = MTLResidencySetDescriptor()
            set.label = "Chroma frame resources"
            set.initialCapacity = 128
            guard let command = device.makeCommandBuffer(),
                  let allocator = device.makeCommandAllocator(),
                  let arguments = try? device.makeArgumentTable(descriptor: table),
                  let residency = try? device.makeResidencySet(descriptor: set) else {
                throw RenderError.commandFailure("Could not allocate Metal 4 frame state.")
            }
            self.device = device
            self.command = command
            self.allocator = allocator
            self.arguments = arguments
            self.residency = residency
            self.persistentResidency = persistentResidency
            self.displayHeaps = displayHeaps
        }

        private func keep(_ resource: any MTLResource, key: ObjectIdentifier) -> Bool {
            guard resources[key] == nil else { return false }
            resources[key] = resource
            return true
        }

        func retain(_ texture: any MTLTexture) {
            retain(texture, key: ObjectIdentifier(texture))
        }

        private func retain(_ texture: any MTLTexture, key: ObjectIdentifier) {
            if persistentResidency != nil, texture.heap != nil {
                heapResources.append(texture)
                return
            }
            guard keep(texture, key: key), persistentResidency == nil else { return }
            addAllocation(Metal4Residency.backing(of: texture))
        }

        func retain(_ buffer: any MTLBuffer) {
            if persistentResidency != nil, buffer.heap != nil {
                heapResources.append(buffer)
                return
            }
            if keep(buffer, key: ObjectIdentifier(buffer)), persistentResidency == nil { addAllocation(buffer) }
        }

        func setBuffer(_ buffer: any MTLBuffer, offset: Int, index: Int) {
            let address = buffer.gpuAddress + UInt64(offset)
            guard boundBuffers[index] != address else { return }
            retain(buffer)
            arguments.setAddress(address, index: index)
            boundBuffers[index] = address
        }

        func setTexture(_ texture: any MTLTexture, index: Int, residency: Metal4Residency.Lease?) {
            let key = ObjectIdentifier(texture)
            guard boundTextures[index] != key else { return }
            if let residency {
                directLeases.append(residency)
            } else {
                retain(texture, key: key)
            }
            arguments.setTexture(texture.gpuResourceID, index: index)
            boundTextures[index] = key
        }

        func setBytes(_ bytes: UnsafeRawPointer, length: Int, index: Int) throws {
            // The table snapshots addresses, so each dispatch needs immutable storage
            // until completion. Every constant address is aligned to 256 bytes.
            offset = (offset + 255) & ~255
            if constantPage < constants.count, offset + length > constants[constantPage].length {
                constantPage += 1
                offset = 0
            }
            if constantPage == constants.count || length > constants[constantPage].length {
                let bytes = max(Self.pageSize, length)
                guard let page = displayHeaps?.makeBuffer(length: bytes) ?? device.makeBuffer(length: bytes, options: .storageModeShared) else {
                    throw RenderError.commandFailure("Could not allocate Metal 4 constants.")
                }
                let constant = ConstantPage(page, persistent: persistentResidency)
                if constantPage == constants.count { constants.append(constant) }
                else { constants[constantPage] = constant }
            }
            let page = constants[constantPage]
            if offset == 0, page.residency == nil, !page.heapBacked { retain(page.buffer) }
            page.contents.advanced(by: offset).copyMemory(from: bytes, byteCount: length)
            let address = page.address + UInt64(offset)
            arguments.setAddress(address, index: index)
            boundBuffers[index] = address
            offset += length
        }

        private func addAllocation(_ allocation: any MTLAllocation) {
            guard residencyTiming != nil else {
                residency.addAllocation(allocation)
                return
            }
            let start = DispatchTime.now().uptimeNanoseconds
            residency.addAllocation(allocation)
            residencyTiming?.addNanoseconds += DispatchTime.now().uptimeNanoseconds - start
            residencyTiming?.additions += 1
        }

        func commitResidency(reportBytes: Bool) -> UInt64 {
            var retainedBytes: UInt64 = 0
            if let persistentResidency, !resources.isEmpty || !directLeases.isEmpty {
                let start = residencyTiming == nil ? 0 : DispatchTime.now().uptimeNanoseconds
                persistentResidency.resolve(resources, pinned: directLeases, leases: &leases, transient: &transient)
                if !transient.isEmpty { residency.addAllocations(transient) }
                if start != 0 {
                    residencyTiming?.addNanoseconds += DispatchTime.now().uptimeNanoseconds - start
                    residencyTiming?.additions += UInt64(transient.count)
                }
            }
            let start = residencyTiming == nil ? 0 : DispatchTime.now().uptimeNanoseconds
            if let persistentResidency { retainedBytes = persistentResidency.commitChanges(reportBytes: reportBytes) }
            if persistentResidency == nil || !transient.isEmpty {
                residency.commit()
                command.useResidencySet(residency)
                if reportBytes { retainedBytes += residency.allocatedSize }
            }
            if start != 0 {
                residencyTiming?.submitNanoseconds += DispatchTime.now().uptimeNanoseconds - start
                if let work = persistentResidency?.takeMembershipTiming() { residencyTiming?.add(work) }
            }
            return retainedBytes
        }

        func reset() -> ResidencyTiming? {
            let start = residencyTiming == nil ? 0 : DispatchTime.now().uptimeNanoseconds
            if persistentResidency == nil || !transient.isEmpty {
                residency.removeAllAllocations()
                residency.commit()
            }
            if start != 0 { residencyTiming?.recycleNanoseconds += DispatchTime.now().uptimeNanoseconds - start }
            transient.removeAll(keepingCapacity: true)
            leases.removeAll(keepingCapacity: true)
            directLeases.removeAll(keepingCapacity: true)
            heapResources.removeAll(keepingCapacity: true)
            renderPass.colorAttachments[0].texture = nil
            resources.removeAll(keepingCapacity: true)
            for index in boundTextures.indices { boundTextures[index] = nil }
            for index in boundBuffers.indices { boundBuffers[index] = 0 }
            allocator.reset()
            // Keep an ordinary frame's staging pages and release unusually large allocations.
            if constants.count > 4 { constants.removeLast(constants.count - 4) }
            constantPage = 0
            offset = 0
            return residencyTiming
        }
    }
}

final class Metal4Frame {
    private let queue: Metal4FrameQueue
    private var submitted = false
    var measuresResidency = false
    private(set) var residentBytes: UInt64 = 0
    let slot: Metal4FrameQueue.Slot
    let completion = Metal4FrameCompletion()
    private var drawables: [any MTLDrawable] = []
    private var compute: (any MTL4ComputeCommandEncoder)?
    private var computeWork: MTLStages = []
    private var needsBarrier = false

    private static let producerStages: MTLStages = [.dispatch, .blit, .fragment]

    fileprivate init(queue: Metal4FrameQueue, slot: Metal4FrameQueue.Slot) {
        self.queue = queue
        self.slot = slot
        slot.command.beginCommandBuffer(allocator: slot.allocator)
    }

    deinit {
        if !submitted {
            finishCompute()
            slot.command.endCommandBuffer()
            _ = queue.recycle(slot)
        }
    }

    func makeComputeEncoder() -> (any MTL4ComputeCommandEncoder)? {
        // Metal 4 can encode dispatches and copies in a single pass. The logical
        // encoder boundaries still order the compositor's separate GPU operations.
        if let compute {
            needsBarrier = true
            return compute
        }
        guard let encoder = slot.command.makeComputeCommandEncoder() else { return nil }
        encoder.label = "Chroma frame compute and copies"
        encoder.barrier(afterQueueStages: Self.producerStages, beforeStages: [.dispatch, .blit], visibilityOptions: .device)
        encoder.setArgumentTable(slot.arguments)
        compute = encoder
        return encoder
    }

    func requireComputeBarrier() { needsBarrier = true }

    func prepareComputeWork(_ stages: MTLStages, encoder: any MTL4ComputeCommandEncoder) {
        if needsBarrier, !computeWork.isEmpty {
            encoder.barrier(afterEncoderStages: computeWork, beforeEncoderStages: stages, visibilityOptions: .device)
        }
        needsBarrier = false
        // Keep earlier stage bits. A barrier ordering previous work before dispatch
        // doesn't order that work against a later blit until the next logical boundary.
        computeWork.formUnion(stages)
    }

    private func finishCompute() {
        compute?.endEncoding()
        compute = nil
        computeWork = []
        needsBarrier = false
    }

    func makeRenderEncoder(_ source: MTLRenderPassDescriptor) -> (any MTL4RenderCommandEncoder)? {
        finishCompute()
        let descriptor = slot.renderPass
        let input = source.colorAttachments[0]!
        let attachment = descriptor.colorAttachments[0]!
        attachment.texture = input.texture
        attachment.loadAction = input.loadAction
        attachment.storeAction = input.storeAction
        attachment.clearColor = input.clearColor
        if let texture = input.texture, !texture.isFramebufferOnly { slot.retain(texture) }
        guard let encoder = slot.command.makeRenderCommandEncoder(descriptor: descriptor) else { return nil }
        encoder.barrier(afterQueueStages: Self.producerStages, beforeStages: .fragment, visibilityOptions: .device)
        encoder.setArgumentTable(slot.arguments, stages: .fragment)
        return encoder
    }

    func registerResource(_ resource: any MTLResource) -> Metal4Residency.Lease? {
        guard resource.heap == nil else { return nil }
        return queue.persistentResidency?.register(resource)
    }

    func present(_ drawable: any MTLDrawable, residency: (any MTLResidencySet)?) {
        if let residency { slot.command.useResidencySet(residency) }
        drawables.append(drawable)
    }

    func commit(_ handler: (@Sendable (FrameCompletion) -> Void)?) {
        precondition(!submitted)
        submitted = true
        finishCompute()
        residentBytes = queue.submit(slot, drawables: drawables, measureResidency: measuresResidency) { [slot, queue, completion] result in
            var result = result
            result.residencyTiming = queue.recycle(slot)
            completion.finish(result)
            handler?(result)
        }
        drawables.removeAll()
    }

    func waitForCompletion() -> FrameCompletion {
        precondition(submitted)
        return completion.wait()
    }
}

final class Metal4FrameCompletion: Sendable {
    private struct State: Sendable {
        var result: FrameCompletion?
        var pending: DispatchGroup?
    }
    private let state = Mutex(State())

    var result: FrameCompletion? { state.withLock { $0.result } }

    func finish(_ result: FrameCompletion) {
        let pending = state.withLock { state in
            state.result = result
            return state.pending
        }
        pending?.leave()
    }

    func wait() -> FrameCompletion {
        // Only readback and synchronous benchmarks need a waiting group.
        let pending: DispatchGroup? = state.withLock { state in
            guard state.result == nil else { return nil }
            if let pending = state.pending { return pending }
            let pending = DispatchGroup()
            pending.enter()
            state.pending = pending
            return pending
        }
        pending?.wait()
        return state.withLock { $0.result! }
    }
}

extension MetalContext {
    func makeFrameCommand(label: String, measureResidency: Bool = false) throws -> FrameCommand {
        let command: FrameCommand
        if let metal4Frames {
            command = .metal4(try metal4Frames.makeFrame(measureResidency: measureResidency))
        } else {
            guard let legacy = queue.makeCommandBuffer() else { throw RenderError.commandFailure(nil) }
            command = .legacy(legacy)
        }
        command.label = label
        return command
    }
}
