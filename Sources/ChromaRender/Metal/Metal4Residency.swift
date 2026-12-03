import Dispatch
import Foundation
import Metal
import Synchronization

/// Owns the queue's residency membership. A cache entry and any commands using
/// it hold the same lease, so eviction can't remove an in-flight allocation.
final class Metal4Residency: @unchecked Sendable {
    final class Lease: @unchecked Sendable {
        fileprivate weak var owner: Metal4Residency?
        fileprivate let resource: any MTLResource
        fileprivate let backing: any MTLResource
        fileprivate let publication = Atomic<UInt64>(0)

        fileprivate init(owner: Metal4Residency, resource: any MTLResource, backing: any MTLResource) {
            self.owner = owner
            self.resource = resource
            self.backing = backing
        }

        deinit {
            let generation = publication.load(ordering: .relaxed)
            if generation != 0 {
                owner?.release(ObjectIdentifier(resource), backing: ObjectIdentifier(backing), generation: generation)
            }
        }
    }

    private struct Registration {
        weak var lease: Lease?
        let generation: UInt64
    }

    private struct Backing {
        let resource: any MTLResource
        var leases: Int
    }

    private struct Membership: @unchecked Sendable {
        var registrations: [ObjectIdentifier: Registration] = [:]
        var backings: [ObjectIdentifier: Backing] = [:]
        var added: [ObjectIdentifier: any MTLAllocation] = [:]
        var removed: [ObjectIdentifier: any MTLAllocation] = [:]
        var nextGeneration: UInt64 = 0
        var removalScheduled = false
        var committedBytes: UInt64?
        var timing = ResidencyTiming()
    }

    private static let profilesMembership = ProcessInfo.processInfo.environment["CHROMA_BENCH_RESIDENCY"] == "1"

    let set: any MTLResidencySet
    private let membership = Mutex(Membership())
    private let cleanup = DispatchQueue(label: "Chroma display residency eviction", qos: .utility)

    init(device: any MTLDevice) throws {
        let descriptor = MTLResidencySetDescriptor()
        descriptor.label = "Chroma display caches"
        descriptor.initialCapacity = 512
        set = try device.makeResidencySet(descriptor: descriptor)
    }

    func register(_ resource: any MTLResource, backing: (any MTLResource)? = nil,
                  deferUntilUsed: Bool = false) -> Lease {
        let lease = Lease(owner: self, resource: resource, backing: backing ?? Self.backing(of: resource))
        guard !deferUntilUsed else { return lease }
        let start = Self.profilesMembership ? DispatchTime.now().uptimeNanoseconds : 0
        return membership.withLock { state in
            if let current = state.registrations[ObjectIdentifier(resource)]?.lease { return current }
            publish(lease, in: &state)
            if start != 0 {
                state.timing.registrations += 1
                state.timing.registrationNanoseconds += DispatchTime.now().uptimeNanoseconds - start
            }
            return lease
        }
    }

    /// Publish the new bindings owned by this submission in one batch. Existing
    /// leases already protect the backing allocations from eviction.
    private func publish(_ lease: Lease, in state: inout Membership) {
        let id = ObjectIdentifier(lease.resource)
        let backingID = ObjectIdentifier(lease.backing)
        state.nextGeneration &+= 1
        let generation = state.nextGeneration
        lease.publication.store(generation, ordering: .relaxed)
        state.registrations[id] = Registration(lease: lease, generation: generation)
        if state.backings[backingID] != nil {
            state.backings[backingID]?.leases += 1
        } else {
            state.backings[backingID] = Backing(resource: lease.backing, leases: 1)
            if state.removed.removeValue(forKey: backingID) == nil { state.added[backingID] = lease.backing }
        }
    }

    /// Raw bindings can outlive their cache entry. Use the command's own set
    /// for any such resource whose lease has gone away.
    func resolve(_ resources: [ObjectIdentifier: any MTLResource], pinned: [Lease] = [],
                 leases: inout [Lease], transient: inout [any MTLAllocation]) {
        membership.withLock { state in
            let start = Self.profilesMembership ? DispatchTime.now().uptimeNanoseconds : 0
            var additions: UInt64 = 0
            for lease in pinned where lease.publication.load(ordering: .relaxed) == 0 {
                publish(lease, in: &state)
                additions += 1
            }
            if start != 0 {
                state.timing.registrations += additions
                state.timing.registrationNanoseconds += DispatchTime.now().uptimeNanoseconds - start
            }
            for (id, resource) in resources {
                if let lease = state.registrations[id]?.lease {
                    leases.append(lease)
                } else {
                    transient.append(Self.backing(of: resource))
                }
            }
        }
    }

    func addHeap(_ heap: any MTLHeap) {
        membership.withLock { $0.added[ObjectIdentifier(heap)] = heap }
    }

    func removeHeap(_ heap: any MTLHeap) {
        membership.withLock { state in
            let id = ObjectIdentifier(heap)
            if state.added.removeValue(forKey: id) == nil { state.removed[id] = heap }
        }
    }

    func commitChanges(reportBytes: Bool = false) -> UInt64 {
        membership.withLock { state in
            if !state.added.isEmpty || !state.removed.isEmpty {
                if !state.removed.isEmpty { set.removeAllocations(Array(state.removed.values)) }
                if !state.added.isEmpty { set.addAllocations(Array(state.added.values)) }
                set.commit()
                state.committedBytes = nil
                state.added.removeAll(keepingCapacity: true)
                state.removed.removeAll(keepingCapacity: true)
            }
            guard reportBytes else { return 0 }
            if let bytes = state.committedBytes { return bytes }
            let bytes = set.allocatedSize
            state.committedBytes = bytes
            return bytes
        }
    }

    func takeMembershipTiming() -> ResidencyTiming {
        membership.withLock { state in
            let timing = state.timing
            state.timing = ResidencyTiming()
            return timing
        }
    }

    private func release(_ textureID: ObjectIdentifier, backing: ObjectIdentifier, generation: UInt64) {
        let start = Self.profilesMembership ? DispatchTime.now().uptimeNanoseconds : 0
        let schedule = membership.withLock { state in
            defer {
                if start != 0 { state.timing.evictionNanoseconds += DispatchTime.now().uptimeNanoseconds - start }
            }
            if state.registrations[textureID]?.generation == generation {
                state.registrations[textureID] = nil
            }
            guard let count = state.backings[backing]?.leases else { return false }
            if count > 1 {
                state.backings[backing]?.leases -= 1
                return false
            }
            guard let resource = state.backings.removeValue(forKey: backing)?.resource,
                  state.added.removeValue(forKey: backing) == nil else { return false }
            state.removed[backing] = resource
            guard !state.removalScheduled else { return false }
            state.removalScheduled = true
            return true
        }
        if schedule {
            // A cache can disappear with no subsequent frame to flush it.
            cleanup.asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self] in
                guard let self else { return }
                membership.withLock { $0.removalScheduled = false }
                _ = commitChanges()
            }
        }
    }

    static func backing(of resource: any MTLResource) -> any MTLResource {
        guard var texture = resource as? any MTLTexture else { return resource }
        while let parent = texture.parent { texture = parent }
        if let buffer = texture.buffer { return buffer }
        return texture
    }
}

extension MetalContext {
    /// Keeps a cached display allocation resident while its owner and submissions use it.
    func registerDisplayResource(_ resource: any MTLResource, backing: (any MTLResource)? = nil,
                                 deferUntilUsed: Bool = false) -> Metal4Residency.Lease? {
        guard let residency = metal4Frames?.persistentResidency, resource.heap == nil else { return nil }
        return residency.register(resource, backing: backing, deferUntilUsed: deferUntilUsed)
    }
}
