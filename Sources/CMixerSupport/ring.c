#include "CMixerSupport.h"

#include <stdatomic.h>
#include <stdlib.h>

struct vm_ring {
    float *buf;
    uint32_t capacity;        /* number of floats, always a power of two */
    uint32_t mask;            /* capacity - 1 */
    _Atomic uint32_t head;    /* read cursor  (consumer advances) — free-running */
    _Atomic uint32_t tail;    /* write cursor (producer advances) — free-running */
};

/* head/tail are free-running uint32 counters masked only on buffer access. The unsigned
 * difference (tail - head) is the fill count and is wrap-safe as long as it never exceeds
 * capacity (which write() enforces). head == tail means empty; difference == capacity
 * means full — the two are distinct, so no slot needs to be reserved. */

static uint32_t next_pow2(uint32_t v) {
    if (v < 2) return 2;
    v--;
    v |= v >> 1;
    v |= v >> 2;
    v |= v >> 4;
    v |= v >> 8;
    v |= v >> 16;
    v++;
    return v;
}

vm_ring *vm_ring_create(uint32_t min_floats) {
    vm_ring *r = (vm_ring *)calloc(1, sizeof(vm_ring));
    if (!r) return NULL;
    uint32_t cap = next_pow2(min_floats);
    r->buf = (float *)calloc(cap, sizeof(float));
    if (!r->buf) {
        free(r);
        return NULL;
    }
    r->capacity = cap;
    r->mask = cap - 1;
    atomic_store_explicit(&r->head, 0, memory_order_relaxed);
    atomic_store_explicit(&r->tail, 0, memory_order_relaxed);
    return r;
}

void vm_ring_destroy(vm_ring *r) {
    if (!r) return;
    free(r->buf);
    free(r);
}

uint32_t vm_ring_capacity(const vm_ring *r) {
    return r->capacity;
}

uint32_t vm_ring_count(const vm_ring *r) {
    uint32_t t = atomic_load_explicit(&r->tail, memory_order_acquire);
    uint32_t h = atomic_load_explicit(&r->head, memory_order_acquire);
    return t - h;
}

uint32_t vm_ring_write(vm_ring *r, const float *src, uint32_t n) {
    uint32_t t = atomic_load_explicit(&r->tail, memory_order_relaxed);
    uint32_t h = atomic_load_explicit(&r->head, memory_order_acquire);
    uint32_t freeSpace = r->capacity - (t - h);
    if (n > freeSpace) n = freeSpace;
    uint32_t mask = r->mask;
    for (uint32_t i = 0; i < n; i++) {
        r->buf[(t + i) & mask] = src[i];
    }
    atomic_store_explicit(&r->tail, t + n, memory_order_release);
    return n;
}

uint32_t vm_ring_read(vm_ring *r, float *dst, uint32_t n) {
    uint32_t h = atomic_load_explicit(&r->head, memory_order_relaxed);
    uint32_t t = atomic_load_explicit(&r->tail, memory_order_acquire);
    uint32_t avail = t - h;
    if (n > avail) n = avail;
    uint32_t mask = r->mask;
    for (uint32_t i = 0; i < n; i++) {
        dst[i] = r->buf[(h + i) & mask];
    }
    atomic_store_explicit(&r->head, h + n, memory_order_release);
    return n;
}

void vm_ring_clear(vm_ring *r) {
    /* Consumer-side: jump head up to the current tail, discarding buffered data. */
    uint32_t t = atomic_load_explicit(&r->tail, memory_order_acquire);
    atomic_store_explicit(&r->head, t, memory_order_release);
}
