#ifndef CMIXER_SUPPORT_H
#define CMIXER_SUPPORT_H

#include <stdint.h>

/*
 * vm_ring — a lock-free single-producer / single-consumer float ring buffer.
 *
 * The producer is a hard real-time audio callback (a Core Audio IOProc or an
 * AVAudioSourceNode render block); the consumer is a normal thread (file writer) or
 * another real-time render block. The whole API is plain C with C11 atomics so neither
 * side ever allocates, locks, or calls into the Swift/ObjC runtime on the hot path.
 *
 * Exactly one thread may call vm_ring_write and exactly one (different) thread may call
 * vm_ring_read. vm_ring_count is safe to call from either side (observational only).
 */

typedef struct vm_ring vm_ring;

/* Allocate a ring holding at least `min_floats` floats (rounded up to a power of two).
 * Returns NULL on allocation failure. Allocation happens here, never in read/write. */
vm_ring *vm_ring_create(uint32_t min_floats);

void vm_ring_destroy(vm_ring *r);

/* Number of floats currently available to read. */
uint32_t vm_ring_count(const vm_ring *r);

/* Total capacity in floats. */
uint32_t vm_ring_capacity(const vm_ring *r);

/* Producer side. Writes up to `n` floats; returns the number actually written
 * (fewer than `n` when the ring is near full — the "discard on overflow" behaviour). */
uint32_t vm_ring_write(vm_ring *r, const float *src, uint32_t n);

/* Consumer side. Reads up to `n` floats into `dst`; returns the number actually read
 * (fewer than `n`, including 0, when the ring is near empty — caller zero-fills). */
uint32_t vm_ring_read(vm_ring *r, float *dst, uint32_t n);

/* Discard all currently-buffered data (consumer side; e.g. on input re-enable). */
void vm_ring_clear(vm_ring *r);

#endif /* CMIXER_SUPPORT_H */
