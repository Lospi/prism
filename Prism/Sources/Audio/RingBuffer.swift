import Foundation
import Synchronization

/// Single-producer, single-consumer ring of planar float audio. One thread writes, one reads;
/// neither ever blocks or allocates, so the audio thread can use either end.
nonisolated final class RingBuffer: @unchecked Sendable {
    let channels: Int
    let capacity: Int
    private let storage: UnsafeMutablePointer<Float>
    /// Total frames ever written / read; their difference is what's buffered.
    private let written = Atomic<Int>(0)
    private let read = Atomic<Int>(0)

    // Reserve recent input behind the consumer without shrinking producer space.
    private let history: Int
    var readPosition: Int { read.load(ordering: .relaxed) }

    init(channels: Int, capacity: Int, history: Int = 0) {
        self.history = history
        let capacity = capacity + history
        self.channels = channels
        self.capacity = capacity
        storage = .allocate(capacity: channels * capacity)
        storage.initialize(repeating: 0, count: channels * capacity)
        // The audio thread reads this; if the system pages it out under memory pressure, the
        // callback waits for it and the output glitches. Keep it resident.
        locked = mlock(storage, channels * capacity * MemoryLayout<Float>.size) == 0
    }

    private var locked = false

    deinit {
        if locked { munlock(storage, channels * capacity * MemoryLayout<Float>.size) }
        storage.deallocate()
    }

    var available: Int { written.load(ordering: .acquiring) - read.load(ordering: .acquiring) }
    var space: Int { capacity - history - available }
    var writePosition: Int { written.load(ordering: .acquiring) }

    #if PRISM_REPLAY_AUDIT
    private let rejected = Atomic(0)
    var rejectedFrames: Int { rejected.load(ordering: .relaxed) }
    #endif

    // MARK: Producer

    /// Writes `frames` of interleaved audio with `stride` samples per frame, taking the first
    /// `channels` of each frame (or `nil` for silence). Drops what doesn't fit.
    func write(interleaved source: UnsafePointer<Float>?, stride: Int, frames: Int) {
        let start = written.load(ordering: .relaxed)
        let count = min(frames, capacity - history - (start - read.load(ordering: .acquiring)))
        #if PRISM_REPLAY_AUDIT
        if count < frames { rejected.add(frames - count, ordering: .relaxed) }
        #endif
        guard count > 0 else { return }
        let offset = start % capacity
        let first = min(count, capacity - offset)
        let second = count - first
        if let source {
            for c in 0..<channels {
                let channel = storage + c * capacity
                let srcOffset = Swift.min(c, stride - 1)
                let dstFirst = channel + offset
                for i in 0..<first {
                    dstFirst[i] = source[i * stride + srcOffset]
                }
                if second > 0 {
                    let tailSource = source + first * stride + srcOffset
                    for i in 0..<second {
                        channel[i] = tailSource[i * stride]
                    }
                }
            }
        } else {
            let firstBytes = first * MemoryLayout<Float>.size
            let secondBytes = second * MemoryLayout<Float>.size
            for c in 0..<channels {
                let channel = storage + c * capacity
                memset(channel + offset, 0, firstBytes)
                if second > 0 { memset(channel, 0, secondBytes) }
            }
        }
        written.store(start + count, ordering: .releasing)
    }

    /// Writes planar blocks directly from raw channel pointers (zero intermediate array allocation).
    func write(channelPointers: UnsafePointer<UnsafeMutablePointer<Float>>, frames: Int) {
        let start = written.load(ordering: .relaxed)
        let count = min(frames, capacity - history - (start - read.load(ordering: .acquiring)))
        #if PRISM_REPLAY_AUDIT
        if count < frames { rejected.add(frames - count, ordering: .relaxed) }
        #endif
        guard count > 0 else { return }
        let offset = start % capacity
        let first = min(count, capacity - offset)
        let second = count - first
        for c in 0..<channels {
            let channel = storage + c * capacity
            let src = channelPointers[c]
            (channel + offset).update(from: src, count: first)
            if second > 0 { channel.update(from: src + first, count: second) }
        }
        written.store(start + count, ordering: .releasing)
    }

    /// Writes planar blocks, one array per channel.
    func write(_ blocks: [[Float]]) {
        let frames = blocks.first?.count ?? 0
        let start = written.load(ordering: .relaxed)
        let count = min(frames, capacity - history - (start - read.load(ordering: .acquiring)))
        #if PRISM_REPLAY_AUDIT
        if count < frames { rejected.add(frames - count, ordering: .relaxed) }
        #endif
        guard count > 0 else { return }
        for c in 0..<channels {
            let channel = storage + c * capacity
            blocks[c].withUnsafeBufferPointer { block in
                let first = min(count, capacity - start % capacity)
                (channel + start % capacity).update(from: block.baseAddress!, count: first)
                if first < count { channel.update(from: block.baseAddress! + first, count: count - first) }
            }
        }
        written.store(start + count, ordering: .releasing)
    }

    // MARK: Consumer

    /// Find a unique stereo onset following digital silence near the player
    /// clock estimate. Never move the SPSC read cursor backwards.
    func opening(near estimate: Int, rate: Double, floor: Int) -> Int? {
        guard channels == 2, history > 0 else { return nil }
        let radius = Int(rate * 0.12)
        let quiet = max(1, Int(rate * 0.015))
        let lower = max(0, floor, readPosition - history, estimate - radius - quiet)
        let upper = min(writePosition, estimate + radius + 1)
        guard upper - lower > quiet else { return nil }
        var run = 0
        var found: Int?
        for frame in lower..<upper {
            let index = frame % capacity
            if storage[index] == 0 && storage[index + capacity] == 0 {
                run += 1
            } else {
                if run >= quiet {
                    guard found == nil else { return nil }
                    found = frame
                }
                run = 0
            }
        }
        return found
    }

    func recentStereo(from start: Int) -> [[Float]]? {
        let count = readPosition - start
        guard channels == 2, start >= 0, count > 0, count <= history else { return nil }
        return (0..<2).map { channel in
            [Float](unsafeUninitializedCapacity: count) { buffer, initialized in
                peek(channel: channel, into: buffer.baseAddress!, frames: count, offset: -count)
                initialized = count
            }
        }
    }

    /// Returns a contiguous read pointer for `frames` of channel `c`, copying into `scratch`
    /// only on the rare ring wrap-around boundary.
    func readSpan(channel c: Int, frames: Int, scratch: UnsafeMutablePointer<Float>) -> UnsafePointer<Float> {
        let offset = read.load(ordering: .relaxed) % capacity
        let channel = storage + c * capacity
        if offset + frames <= capacity {
            return UnsafePointer(channel + offset)
        }
        let first = capacity - offset
        scratch.update(from: channel + offset, count: first)
        (scratch + first).update(from: channel, count: frames - first)
        return UnsafePointer(scratch)
    }

    /// Copies `frames` of one channel, starting `offset` frames into what's buffered, without consuming.
    func peek(channel c: Int, into destination: UnsafeMutablePointer<Float>, frames: Int, offset: Int = 0) {
        let start = read.load(ordering: .relaxed) + offset
        let channel = storage + c * capacity
        let first = min(frames, capacity - start % capacity)
        destination.update(from: channel + start % capacity, count: first)
        if first < frames { (destination + first).update(from: channel, count: frames - first) }
    }

    func consume(_ frames: Int) {
        read.store(read.load(ordering: .relaxed) + min(frames, available), ordering: .releasing)
    }

    /// Reads everything buffered into planar arrays.
    func readAll() -> [[Float]] {
        let count = available
        guard count > 0 else { return [] }
        let blocks = (0..<channels).map { c in
            [Float](unsafeUninitializedCapacity: count) { buffer, initialized in
                peek(channel: c, into: buffer.baseAddress!, frames: count)
                initialized = count
            }
        }
        consume(count)
        return blocks
    }

    /// Reads into caller-owned planar arrays, keeping their capacity between reads.
    func readAll(into blocks: inout [[Float]]) {
        let count = available
        guard count > 0 else {
            for channel in 0..<channels { blocks[channel].removeAll(keepingCapacity: true) }
            return
        }
        for channel in 0..<channels {
            let extra = count - blocks[channel].count
            if extra > 0 {
                blocks[channel].append(contentsOf: repeatElement(0, count: extra))
            } else if extra < 0 {
                blocks[channel].removeLast(-extra)
            }
            blocks[channel].withUnsafeMutableBufferPointer {
                peek(channel: channel, into: $0.baseAddress!, frames: count)
            }
        }
        consume(count)
    }

    /// Discards everything up to absolute position `position` (from `writePosition`).
    func discard(upTo position: Int) {
        let current = read.load(ordering: .relaxed)
        if position > current { read.store(min(position, written.load(ordering: .acquiring)), ordering: .releasing) }
    }
}
