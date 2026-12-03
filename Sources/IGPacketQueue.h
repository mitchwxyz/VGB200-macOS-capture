#pragma once

#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
    uint8_t *bytes;
    size_t size;
    uint32_t samples;
    int64_t samplePosition;
    uint64_t timestampNS;
} IGPacket;

// One producer and one consumer. The caller owns a slot until it publishes or pops it.
typedef struct {
    IGPacket *slots;
    uint8_t *storage;
    size_t count;
    _Atomic size_t written;
    _Atomic size_t read;
} IGPacketQueue;

int IGPacketQueueInit(IGPacketQueue *queue, size_t count, size_t slotBytes);
void IGPacketQueueDestroy(IGPacketQueue *queue);
IGPacket *IGPacketQueueReserve(IGPacketQueue *queue);
void IGPacketQueuePublish(IGPacketQueue *queue);
const IGPacket *IGPacketQueuePeek(IGPacketQueue *queue);
void IGPacketQueuePop(IGPacketQueue *queue);
