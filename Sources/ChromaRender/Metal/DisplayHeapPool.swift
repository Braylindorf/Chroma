import Dispatch
import Metal
import Synchronization

/// Metal 4 display allocations share resident pages. The allocator reuses only
/// memory Metal has released, including resources still held by a submission.
final class DisplayHeapPool: @unchecked Sendable {
    enum Usage: Int, CaseIterable {
        case display, scratch, parameters

        /// A target for packing small resources. A large texture gets an aligned
        /// page sized for that texture rather than an additional slab of padding.
        var pageTarget: Int {
            switch self {
            case .display, .scratch: 4 * 1024 * 1024
            case .parameters: 256 * 1024
            }
        }

        var budget: Int {
            switch self {
            case .display: 160 * 1024 * 1024
            case .scratch: 48 * 1024 * 1024
            case .parameters: 8 * 1024 * 1024
            }
        }

        var storageMode: MTLStorageMode {
            self == .parameters ? .shared : .private
        }
    }

    private struct Pages: @unchecked Sendable {
        var heaps: [any MTLHeap] = []
        var bytes = 0
    }

    private struct State {
        var pools = Array(repeating: Pages(), count: Usage.allCases.count)
        var needsTrim = false
        var trimScheduled = false
    }

    // A new texture leaves the allocator before any caller initializes or binds it.
    private struct Allocation<Resource>: @unchecked Sendable {
        let resource: Resource
    }

    private let device: any MTLDevice
    private let residency: Metal4Residency
    private let state = Mutex(State())
    private let cleanup = DispatchQueue(label: "Chroma display heaps", qos: .utility)

    init(device: any MTLDevice, residency: Metal4Residency) {
        self.device = device
        self.residency = residency
    }

    func makeTexture(_ descriptor: MTLTextureDescriptor, usage: Usage) -> (any MTLTexture)? {
        allocate(device.heapTextureSizeAndAlign(descriptor: descriptor), usage: usage) {
            $0.makeTexture(descriptor: descriptor)
        }
    }

    func makeBuffer(length: Int) -> (any MTLBuffer)? {
        let options: MTLResourceOptions = .storageModeShared
        return allocate(device.heapBufferSizeAndAlign(length: length, options: options), usage: .parameters) {
            $0.makeBuffer(length: length, options: options)
        }
    }

    private func allocate<Resource>(_ size: MTLSizeAndAlign, usage: Usage,
                                    make: (any MTLHeap) -> Resource?) -> Resource? {
        guard size.size > 0, size.align > 0, size.size <= usage.budget else { return nil }
        let allocation: Allocation<Resource>? = state.withLock { state in
            let index = usage.rawValue
            for heap in state.pools[index].heaps where heap.maxAvailableSize(alignment: size.align) >= size.size {
                if let resource = make(heap) {
                    state.needsTrim = true
                    return Allocation(resource: resource)
                }
            }
            let capacity = max(size.size, min(usage.pageTarget, max(512 * 1024, size.size * 4)))
            let bytes = (capacity + size.align - 1) & ~(size.align - 1)
            guard state.pools[index].bytes + bytes <= usage.budget else { return nil }
            let page = MTLHeapDescriptor()
            page.size = bytes
            page.storageMode = usage.storageMode
            page.hazardTrackingMode = .untracked
            guard let heap = device.makeHeap(descriptor: page), let resource = make(heap) else { return nil }
            state.pools[index].heaps.append(heap)
            state.pools[index].bytes += heap.size
            state.needsTrim = true
            residency.addHeap(heap)
            return Allocation(resource: resource)
        }
        return allocation?.resource
    }

    /// Coalesce retirements after Metal has released the retained resources in
    /// completed slots. Keep one empty page per pool across short bursts.
    func scheduleTrim() {
        let shouldSchedule = state.withLock { state in
            guard state.needsTrim, !state.trimScheduled else { return false }
            state.trimScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        cleanup.asyncAfter(deadline: .now() + .milliseconds(60)) { [weak self] in
            self?.trim(keepSpare: true)
        }
    }

    func purgeUnused() {
        trim(keepSpare: false)
    }

    private func trim(keepSpare: Bool) {
        let changed = state.withLock { state in
            if keepSpare { state.trimScheduled = false }
            state.needsTrim = false
            var changed = false
            for usage in Usage.allCases {
                let index = usage.rawValue
                var retired: [any MTLHeap] = []
                var keepNextEmpty = keepSpare
                state.pools[index].heaps.removeAll { heap in
                    guard heap.usedSize == 0 else { return false }
                    if keepNextEmpty, heap.size <= usage.pageTarget {
                        keepNextEmpty = false
                        return false
                    }
                    retired.append(heap)
                    return true
                }
                for heap in retired {
                    state.pools[index].bytes -= heap.size
                    residency.removeHeap(heap)
                    changed = true
                }
            }
            return changed
        }
        if changed { _ = residency.commitChanges() }
    }
}
