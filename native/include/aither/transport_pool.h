#ifndef AITHER_TRANSPORT_POOL_H
#define AITHER_TRANSPORT_POOL_H

#include "aither/transport.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct aither_transport_pool aither_transport_pool;

/* Maximum native worker threads in one pool. Raised from 64 after the
 * issue #105 measurements in docs/performance.md: at 256 workers the
 * pool stays cheap in RSS and CPU on loopback, so the cap is a sanity
 * bound on thread creation, not the I/O concurrency limit hosts hit
 * first. Provider quotas and file descriptors bound real deployments
 * earlier; see docs/concurrency.md. */
#define AITHER_TRANSPORT_POOL_MAX_WORKERS 256

typedef enum {
    AITHER_POOL_EVENT_DATA = 1,
    AITHER_POOL_EVENT_COMPLETED = 2,
    AITHER_POOL_EVENT_FAILED = 3,
    AITHER_POOL_EVENT_CANCELLED = 4
} aither_transport_pool_event_type;

typedef enum {
    AITHER_POOL_OK = 0,
    AITHER_POOL_INVALID_ARGUMENT = 1,
    AITHER_POOL_QUEUE_FULL = 2,
    AITHER_POOL_OUT_OF_MEMORY = 3,
    AITHER_POOL_NOT_FOUND = 4,
    AITHER_POOL_CLOSED = 5
} aither_transport_pool_status;

typedef struct {
    uint64_t id;
    aither_transport_pool_event_type type;
    aither_transport_status status;
    uint8_t *data;
    size_t data_size;
} aither_transport_pool_event;

typedef struct {
    size_t workers_busy;
    size_t pool_queued;
    double queue_wait_average_ms;
    uint64_t queue_wait_max_ms;
    uint64_t queue_wait_samples;
} aither_transport_pool_stats;

aither_transport_pool *aither_transport_pool_create(
    size_t worker_count,
    size_t max_tasks,
    size_t max_pending_events
);

void aither_transport_pool_destroy(aither_transport_pool *pool);

aither_transport_pool_status aither_transport_pool_submit(
    aither_transport_pool *pool,
    const char *host,
    uint16_t port,
    const uint8_t *request,
    size_t request_size,
    uint32_t timeout_ms,
    uint32_t total_timeout_ms,
    size_t max_response_bytes,
    uint64_t *out_id
);

aither_transport_pool_status aither_transport_pool_submit_with_options(
    aither_transport_pool *pool,
    const char *host,
    uint16_t port,
    const uint8_t *request,
    size_t request_size,
    uint32_t timeout_ms,
    uint32_t total_timeout_ms,
    size_t max_response_bytes,
    int use_tls,
    uint64_t *out_id
);

aither_transport_pool_status aither_transport_pool_cancel(
    aither_transport_pool *pool,
    uint64_t id
);

/* Returns 1 when an event is transferred to out_event, otherwise 0. */
int aither_transport_pool_poll(
    aither_transport_pool *pool,
    aither_transport_pool_event *out_event
);

/*
 * Parks the calling thread until an event is pending for
 * aither_transport_pool_poll, a queued task reaches its deadline, the pool
 * starts closing, or timeout_ms expires. A timeout_ms of 0 only checks.
 * Returns 1 when an event is pending (or the pool is closing), otherwise 0.
 * Worker threads signal the wait when they enqueue an event; they never
 * access caller state. Only the pool owner thread should wait and poll.
 */
int aither_transport_pool_wait(
    aither_transport_pool *pool,
    uint32_t timeout_ms
);

int aither_transport_pool_get_stats(
    aither_transport_pool *pool,
    aither_transport_pool_stats *out_stats
);

void aither_transport_pool_event_dispose(
    aither_transport_pool_event *event
);

#ifdef __cplusplus
}
#endif

#endif
