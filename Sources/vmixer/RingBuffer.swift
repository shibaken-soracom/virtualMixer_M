import CMixerSupport

/// Swift lifetime wrapper over the C lock-free SPSC float ring (`vm_ring`).
///
/// Convenience methods are provided for the consumer side. On the real-time *producer*
/// side (an IOProc / render block), call the C `vm_ring_write` directly on `.raw` to keep
/// the hot path free of any Swift method dispatch.
final class RingBuffer {
    /// The underlying C ring; capture this `OpaquePointer` in real-time callbacks.
    let raw: OpaquePointer

    init(minFloats: Int) {
        guard let r = vm_ring_create(UInt32(minFloats)) else {
            fatalError("vm_ring_create failed for \(minFloats) floats")
        }
        raw = r
    }

    deinit { vm_ring_destroy(raw) }

    var count: Int { Int(vm_ring_count(raw)) }
    var capacity: Int { Int(vm_ring_capacity(raw)) }

    @discardableResult
    func write(_ src: UnsafePointer<Float>, count: Int) -> Int {
        Int(vm_ring_write(raw, src, UInt32(count)))
    }

    @discardableResult
    func read(into dst: UnsafeMutablePointer<Float>, count: Int) -> Int {
        Int(vm_ring_read(raw, dst, UInt32(count)))
    }

    func clear() { vm_ring_clear(raw) }
}
