import Foundation
import OpenIslandSystemAudioAtomics

/// Single-producer / single-consumer float ring (producer: IOProc, consumer: mic tap).
///
/// Index ownership: `writeIndex` is moved only by the producer, `readIndex` only by the
/// consumer. When the ring is full the producer drops the excess samples; when the
/// consumer finds the backlog above `highWater` it skips ahead to `targetFill` itself.
/// Storage is allocated once (`maxCapacity`); `configure` only changes the logical
/// capacity/thresholds and must be called while neither side is running.
final class SystemAudioFloatRing: @unchecked Sendable {
    let maxCapacity: Int
    private(set) var capacity: Int
    private(set) var targetFill: Int
    private(set) var highWater: Int

    private let storage: UnsafeMutablePointer<Float>
    private let writeIndex: UnsafeMutablePointer<UInt64>
    private let readIndex: UnsafeMutablePointer<UInt64>

    init(maxCapacity: Int) {
        precondition(maxCapacity > 0)
        self.maxCapacity = maxCapacity
        self.capacity = maxCapacity
        self.targetFill = max(1, maxCapacity / 4)
        self.highWater = max(1, maxCapacity * 3 / 4)
        self.storage = .allocate(capacity: maxCapacity)
        self.storage.initialize(repeating: 0, count: maxCapacity)
        self.writeIndex = .allocate(capacity: 1)
        self.readIndex = .allocate(capacity: 1)
        sa_atomic_u64_init(writeIndex, 0)
        sa_atomic_u64_init(readIndex, 0)
    }

    convenience init(capacity: Int, targetFill: Int) {
        precondition(capacity > 0)
        precondition(targetFill > 0 && targetFill <= capacity)
        self.init(maxCapacity: capacity)
        configure(capacity: capacity, targetFill: targetFill)
    }

    deinit {
        storage.deinitialize(count: maxCapacity)
        storage.deallocate()
        writeIndex.deallocate()
        readIndex.deallocate()
    }

    /// Only while producer and consumer are both idle.
    func configure(capacity: Int, targetFill: Int) {
        let cap = min(max(1, capacity), maxCapacity)
        self.capacity = cap
        self.targetFill = min(max(1, targetFill), cap)
        self.highWater = max(self.targetFill, cap * 3 / 4)
        reset()
    }

    /// Only while producer and consumer are both idle (stopped IOProc, mixing disabled).
    func reset() {
        sa_atomic_u64_store(writeIndex, 0)
        sa_atomic_u64_store(readIndex, 0)
    }

    var availableSamples: Int {
        let write = sa_atomic_u64_load(writeIndex)
        let read = sa_atomic_u64_load(readIndex)
        return max(0, Self.distance(write, read))
    }

    /// write - read as a signed count. Negative when a reset raced an in-flight read
    /// (the consumer stored a stale index); never traps.
    private static func distance(_ write: UInt64, _ read: UInt64) -> Int {
        Int(truncatingIfNeeded: Int64(bitPattern: write &- read))
    }

    /// Producer only (real-time). Writes what fits; excess samples are dropped.
    /// Never touches `readIndex`.
    func write(from source: UnsafePointer<Float>, count: Int) {
        guard count > 0 else { return }
        let write = sa_atomic_u64_load(writeIndex)
        let read = sa_atomic_u64_load(readIndex)
        let used = Self.distance(write, read)
        // Stale readIndex after a reset race: drop until the consumer resyncs.
        guard used >= 0 else { return }
        let free = max(0, capacity - used)
        let accepted = min(count, free)
        guard accepted > 0 else { return }
        for index in 0..<accepted {
            storage[Int((write + UInt64(index)) % UInt64(capacity))] = source[index]
        }
        sa_atomic_u64_store(writeIndex, write + UInt64(accepted))
    }

    /// Consumer only. Skips stale backlog down to `targetFill`, reads up to `count`
    /// samples and zero-fills the remainder (no index shift for padding).
    func read(into destination: UnsafeMutablePointer<Float>, count: Int) -> Int {
        guard count > 0 else { return 0 }
        var read = sa_atomic_u64_load(readIndex)
        let write = sa_atomic_u64_load(writeIndex)
        var available = Self.distance(write, read)
        if available < 0 {
            // A reset raced our previous read; resync to the producer and start empty.
            sa_atomic_u64_store(readIndex, write)
            read = write
            available = 0
        }
        if available > highWater {
            read = write &- UInt64(targetFill)
            available = targetFill
        }
        let toRead = min(count, available)
        for index in 0..<toRead {
            destination[index] = storage[Int((read + UInt64(index)) % UInt64(capacity))]
        }
        sa_atomic_u64_store(readIndex, read + UInt64(toRead))
        if toRead < count {
            for index in toRead..<count {
                destination[index] = 0
            }
        }
        return toRead
    }
}
