#include "IGPacketQueue.h"
#include <stdlib.h>

int IGPacketQueueInit(IGPacketQueue *queue, size_t count, size_t slotBytes) {
    queue->slots = calloc(count, sizeof(IGPacket));
    queue->storage = calloc(count, slotBytes);
    if (!queue->slots || !queue->storage) {
        IGPacketQueueDestroy(queue);
        return 0;
    }
    queue->count = count;
    atomic_init(&queue->written, 0);
    atomic_init(&queue->read, 0);
    for (size_t i = 0; i < count; ++i) {
        queue->slots[i].bytes = queue->storage + i * slotBytes;
    }
    return 1;
}

void IGPacketQueueDestroy(IGPacketQueue *queue) {
    free(queue->slots);
    free(queue->storage);
    queue->slots = NULL;
    queue->storage = NULL;
}

IGPacket *IGPacketQueueReserve(IGPacketQueue *queue) {
    size_t written = atomic_load_explicit(&queue->written, memory_order_relaxed);
    size_t read = atomic_load_explicit(&queue->read, memory_order_acquire);
    return written - read == queue->count ? NULL : &queue->slots[written % queue->count];
}

void IGPacketQueuePublish(IGPacketQueue *queue) {
    atomic_fetch_add_explicit(&queue->written, 1, memory_order_release);
}

const IGPacket *IGPacketQueuePeek(IGPacketQueue *queue) {
    size_t read = atomic_load_explicit(&queue->read, memory_order_relaxed);
    size_t written = atomic_load_explicit(&queue->written, memory_order_acquire);
    return read == written ? NULL : &queue->slots[read % queue->count];
}

void IGPacketQueuePop(IGPacketQueue *queue) {
    atomic_fetch_add_explicit(&queue->read, 1, memory_order_release);
}
