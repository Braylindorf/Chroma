import Foundation
import Metal

enum PatchMatchMetal {
    private struct Backend: Sendable {
        let device: any MTLDevice
        let queue: any MTLCommandQueue
        let search: any MTLComputePipelineState
        let vote: any MTLComputePipelineState

        init?() {
            let options = MTLCompileOptions()
            options.mathMode = .safe
            guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
                  let library = try? device.makeLibrary(source: shader, options: options),
                  let search = library.makeFunction(name: "patchSearch"),
                  let vote = library.makeFunction(name: "patchVote"),
                  let searchPipeline = try? device.makeComputePipelineState(function: search),
                  let votePipeline = try? device.makeComputePipelineState(function: vote) else { return nil }
            self.device = device
            self.queue = queue
            self.search = searchPipeline
            self.vote = votePipeline
        }

        func buffer<T>(_ values: [T]) -> (any MTLBuffer)? {
            values.withUnsafeBytes { bytes in
                guard let p = bytes.baseAddress else { return nil }
                return device.makeBuffer(bytes: p, length: bytes.count, options: .storageModeShared)
            }
        }
    }

    private static let backend = Backend()

    static func run(_ level: PatchMatch.Level, field initial: [Int32], seed: UInt32, structure: Float,
                    cancellation: RetouchCancellation) throws -> [Int32]? {
        try autoreleasepool {
            guard let backend, let target = backend.buffer(level.target.pixels),
                  let flags = backend.buffer(level.target.flags), let donor = backend.buffer(level.donor.pixels),
                  let usable = backend.buffer(level.usable), let candidates = backend.buffer(level.candidates),
                  var field = backend.buffer(initial), var next = backend.buffer(initial) else { return nil }
            // A submission per level bounds the longest uninterruptible GPU work. Encoder boundaries
            // order reads of the previous pass's field and writes of the next voted target.
            guard let command = backend.queue.makeCommandBuffer() else { return nil }
            func dispatch(_ encoder: any MTLComputeCommandEncoder, _ pipeline: any MTLComputePipelineState) {
                encoder.setComputePipelineState(pipeline)
                encoder.dispatchThreads(MTLSize(width: initial.count, height: 1, depth: 1),
                                        threadsPerThreadgroup: MTLSize(width: pipeline.threadExecutionWidth, height: 1, depth: 1))
                encoder.endEncoding()
            }
            func buffers(_ encoder: any MTLComputeCommandEncoder, _ buffers: [any MTLBuffer],
                         _ parameters: PatchMatch.Parameters) {
                for (index, buffer) in buffers.enumerated() { encoder.setBuffer(buffer, offset: 0, index: index) }
                var p = parameters
                encoder.setBytes(&p, length: MemoryLayout<PatchMatch.Parameters>.stride, index: buffers.count)
            }
            for iteration in 0..<PatchMatchReference.passes {
                try cancellation.check()
                guard let search = command.makeComputeCommandEncoder() else { return nil }
                let p = level.parameters(iteration, seed: seed, structure: structure)
                buffers(search, [target, flags, donor, usable, candidates, field, next], p)
                dispatch(search, backend.search)
                swap(&field, &next)
                if iteration + 1 < PatchMatchReference.passes {
                    guard let vote = command.makeComputeCommandEncoder() else { return nil }
                    buffers(vote, [target, donor, field], p)
                    dispatch(vote, backend.vote)
                }
            }
            command.commit()
            command.waitUntilCompleted()
            try cancellation.check()
            guard command.status == .completed else { return nil }
            let pointer = field.contents().assumingMemoryBound(to: Int32.self)
            return Array(UnsafeBufferPointer(start: pointer, count: initial.count))
        }
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    struct Params {
        int2 targetSize, donorSize, donorOrigin;
        uint candidateCount, iteration, seed;
        float structure;
    };

    constant int2 crossOffsets[] = { int2(0, 0), int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1) };
    bool inside(int2 p, int2 size) { return all(p >= 0) && all(p < size); }
    int2 point(int i, int width) { return int2(i % width, i / width); }
    int indexOf(int2 p, int width) { return p.y * width + p.x; }
    uint hashValue(uint n) {
        n = (n ^ (n >> 16)) * 0x7feb352du;
        n = (n ^ (n >> 15)) * 0x846ca68bu;
        return n ^ (n >> 16);
    }
    uint randomValue(thread uint &state) {
        state = state * 1664525u + 1013904223u;
        return state >> 8;
    }

    void consider(int2 d, int2 xy, device const float4 *target, device const uint *flags,
                  device const float4 *donor, device const uint *usable, device const int *field,
                  constant Params &p, thread float &score, thread int &best) {
        if (!inside(d, p.donorSize)) return;
        int j = indexOf(d, p.donorSize.x);
        if (!usable[j]) return;
        float error = 0;
        for (int k = 0; k < 5; k++) {
            int2 offset = crossOffsets[k], a = xy + offset;
            if (!inside(a, p.targetSize)) continue;
            int i = indexOf(a, p.targetSize.x);
            bool known = flags[i] == 0;
            if (!known && (p.iteration == 0 || field[i] < 0)) continue;
            float4 delta = target[i] - donor[indexOf(d + offset, p.donorSize.x)];
            error += dot(delta, delta) * (known ? 1.0f : 0.035f * p.structure);
        }
        int2 distance = abs(d - xy - p.donorOrigin);
        error += float(distance.x + distance.y) * (0.000002f * p.structure);
        if (error < score) { score = error; best = j; }
    }

    kernel void patchSearch(device const float4 *target [[buffer(0)]], device const uint *flags [[buffer(1)]],
                            device const float4 *donor [[buffer(2)]], device const uint *usable [[buffer(3)]],
                            device const int *candidates [[buffer(4)]], device const int *field [[buffer(5)]],
                            device int *next [[buffer(6)]], constant Params &p [[buffer(7)]],
                            uint i [[thread_position_in_grid]]) {
        if (!flags[i]) { next[i] = -1; return; }
        int2 xy = point(int(i), p.targetSize.x);
        uint state = hashValue(i + p.seed + p.iteration * 0x9e3779b9u);
        int best = field[i];
        float score = FLT_MAX;
        if (best >= 0) consider(point(best, p.donorSize.x), xy, target, flags, donor, usable, field, p, score, best);
        consider(xy + p.donorOrigin, xy, target, flags, donor, usable, field, p, score, best);
        int jump = p.iteration == 1 ? 4 : p.iteration == 2 ? 2 : 1;
        for (int k = 1; k < 5; k++) {
            int2 neighbor = xy + crossOffsets[k] * jump;
            if (!inside(neighbor, p.targetSize)) continue;
            int proposal = field[indexOf(neighbor, p.targetSize.x)];
            if (proposal >= 0) consider(point(proposal, p.donorSize.x) + xy - neighbor, xy,
                                        target, flags, donor, usable, field, p, score, best);
        }
        const int candidate = candidates[randomValue(state) % p.candidateCount];
        consider(point(candidate, p.donorSize.x), xy, target, flags, donor, usable, field, p, score, best);
        for (int radius = max(p.donorSize.x, p.donorSize.y) / 2; radius > 0; radius /= 2) {
            int2 center = point(best, p.donorSize.x);
            uint span = uint(2 * radius + 1);
            int u = int(randomValue(state) % span) - radius;
            int v = int(randomValue(state) % span) - radius;
            consider(center + int2(u, v), xy, target, flags, donor, usable, field, p, score, best);
        }
        next[i] = best;
    }

    kernel void patchVote(device float4 *target [[buffer(0)]], device const float4 *donor [[buffer(1)]],
                          device const int *field [[buffer(2)]], constant Params &p [[buffer(3)]],
                          uint i [[thread_position_in_grid]]) {
        if (field[i] < 0) return;
        int2 xy = point(int(i), p.targetSize.x);
        float4 sum = 0;
        float count = 0;
        for (int k = 0; k < 5; k++) {
            int2 offset = crossOffsets[k], a = xy + offset;
            if (!inside(a, p.targetSize)) continue;
            int neighbor = field[indexOf(a, p.targetSize.x)];
            if (neighbor < 0) continue;
            int2 d = point(neighbor, p.donorSize.x) - offset;
            float weight = k == 0 ? 4.0f : 1.0f;
            sum += donor[indexOf(d, p.donorSize.x)] * weight;
            count += weight;
        }
        target[i] = sum / count;
    }
    """
}
