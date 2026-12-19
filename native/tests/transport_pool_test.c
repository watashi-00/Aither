#include "aither/transport.h"
#include "aither/transport_pool.h"

#include <stdio.h>
#include <string.h>
#include <time.h>
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#endif

/* Process CPU time in milliseconds. clock() is wall time on Windows, so
 * it cannot prove a parked wait is idle there. */
static double process_cpu_ms(void)
{
#ifdef _WIN32
    FILETIME creation;
    FILETIME exit_time;
    FILETIME kernel;
    FILETIME user;
    if (!GetProcessTimes(
            GetCurrentProcess(), &creation, &exit_time, &kernel, &user)) {
        return 0.0;
    }
    ULARGE_INTEGER kernel_total;
    ULARGE_INTEGER user_total;
    kernel_total.LowPart = kernel.dwLowDateTime;
    kernel_total.HighPart = kernel.dwHighDateTime;
    user_total.LowPart = user.dwLowDateTime;
    user_total.HighPart = user.dwHighDateTime;
    return (double)(kernel_total.QuadPart + user_total.QuadPart) / 10000.0;
#else
    return (double)clock() * 1000.0 / (double)CLOCKS_PER_SEC;
#endif
}

#define CHECK(condition, message) \
    do { \
        if (!(condition)) { \
            fprintf(stderr, "transport_pool_test:%d: %s\n", __LINE__, message); \
            goto cleanup; \
        } \
    } while (0)

int main(void)
{
    aither_transport_listener *listener = NULL;
    aither_transport_channel *server = NULL;
    aither_transport_channel *unexpected_connection = NULL;
    aither_transport_pool *pool = NULL;
    int result = 1;
    uint16_t port = 0;
    uint64_t task_id = 0;
    uint64_t queued_task_id = 0;
    uint64_t rejected_id = 0;
    uint64_t deadline;
    uint8_t request_buffer[128];
    size_t request_size = 0;
    size_t received = 0;
    uint8_t response_buffer[32];
    size_t response_size = 0;
    int completed = 0;
    const uint8_t request[] = "GET / HTTP/1.1\r\n\r\n";
    const uint8_t response[] = "ok";
    aither_transport_pool_event event;

    memset(&event, 0, sizeof(event));
    CHECK(
        aither_transport_tcp_listen("127.0.0.1", 0, 8, &listener)
            == AITHER_TRANSPORT_OK,
        "loopback listener should open"
    );
    CHECK(
        aither_transport_listener_port(listener, &port) == AITHER_TRANSPORT_OK
            && port != 0,
        "ephemeral listener port should be available"
    );
    pool = aither_transport_pool_create(1, 1, 1);
    CHECK(pool != NULL, "transport worker pool should create");
    CHECK(
        aither_transport_pool_submit(
            pool,
            "127.0.0.1",
            port,
            request,
            sizeof(request) - 1,
            5000,
            5000,
            sizeof(response_buffer),
            &task_id
        ) == AITHER_POOL_OK,
        "worker task should submit"
    );
    CHECK(
        aither_transport_pool_submit(
            pool,
            "127.0.0.1",
            port,
            request,
            sizeof(request) - 1,
            1000,
            5000,
            sizeof(response_buffer),
            &rejected_id
        ) == AITHER_POOL_QUEUE_FULL,
        "pool should reject submissions beyond its active-task capacity"
    );
    CHECK(
        aither_transport_listener_accept(listener, 2000, 1000, &server)
            == AITHER_TRANSPORT_OK,
        "listener should accept the worker request"
    );
    CHECK(
        aither_transport_channel_receive(
            server,
            request_buffer,
            sizeof(request_buffer),
            1000,
            &request_size
        ) == AITHER_TRANSPORT_OK
            && request_size == sizeof(request) - 1
            && memcmp(request_buffer, request, request_size) == 0,
        "server should receive the worker request"
    );
    CHECK(
        aither_transport_channel_send(server, response, sizeof(response) - 1)
            == AITHER_TRANSPORT_OK,
        "server should send the response"
    );
    aither_transport_channel_close(server);
    server = NULL;

    deadline = aither_transport_monotonic_ms() + 5000;
    while (!completed && aither_transport_monotonic_ms() < deadline) {
        if (!aither_transport_pool_poll(pool, &event)) {
            continue;
        }
        CHECK(event.id == task_id, "pool event should identify the submitted task");
        if (event.type == AITHER_POOL_EVENT_DATA) {
            CHECK(
                event.data_size <= sizeof(response_buffer) - response_size,
                "response data should fit the configured maximum"
            );
            memcpy(
                response_buffer + response_size,
                event.data,
                event.data_size
            );
            response_size += event.data_size;
        } else if (event.type == AITHER_POOL_EVENT_COMPLETED) {
            CHECK(
                event.status == AITHER_TRANSPORT_OK,
                "successful worker task should report an OK status"
            );
            completed = 1;
        } else {
            CHECK(0, "worker task should not fail or be cancelled");
        }
        aither_transport_pool_event_dispose(&event);
    }
    CHECK(completed, "worker task should complete before its deadline");
    CHECK(
        response_size == sizeof(response) - 1
            && memcmp(response_buffer, response, response_size) == 0,
        "worker should return all response bytes"
    );
    CHECK(
        aither_transport_pool_cancel(pool, task_id) == AITHER_POOL_NOT_FOUND,
        "completed task should no longer be cancellable"
    );

    aither_transport_pool_destroy(pool);
    pool = aither_transport_pool_create(1, 2, 4);
    CHECK(pool != NULL, "queued-task worker pool should create");
    task_id = 0;
    CHECK(
        aither_transport_pool_submit(
            pool,
            "127.0.0.1",
            port,
            request,
            sizeof(request) - 1,
            5000,
            5000,
            sizeof(response_buffer),
            &task_id
        ) == AITHER_POOL_OK,
        "blocking worker task should submit"
    );
    CHECK(
        aither_transport_listener_accept(listener, 2000, 1000, &server)
            == AITHER_TRANSPORT_OK,
        "listener should accept the blocking worker request"
    );
    CHECK(
        aither_transport_channel_receive(
            server,
            request_buffer,
            sizeof(request_buffer),
            1000,
            &request_size
        ) == AITHER_TRANSPORT_OK
            && request_size == sizeof(request) - 1,
        "server should receive the blocking worker request"
    );
    CHECK(
        aither_transport_pool_submit(
            pool,
            "127.0.0.1",
            port,
            request,
            sizeof(request) - 1,
            5000,
            5000,
            sizeof(response_buffer),
            &queued_task_id
        ) == AITHER_POOL_OK,
        "second worker task should queue behind the active task"
    );
    aither_transport_pool_stats stats;
    CHECK(
        aither_transport_pool_get_stats(pool, &stats)
            && stats.workers_busy == 1
            && stats.pool_queued == 1,
        "pool statistics should report one busy worker and one queued task"
    );
    CHECK(
        aither_transport_pool_cancel(pool, queued_task_id) == AITHER_POOL_OK,
        "a queued worker task should cancel immediately"
    );
    CHECK(
        aither_transport_pool_submit(
            pool,
            "127.0.0.1",
            port,
            request,
            sizeof(request) - 1,
            5000,
            5000,
            sizeof(response_buffer),
            &rejected_id
        ) == AITHER_POOL_QUEUE_FULL,
        "unpolled terminal tasks should retain their bounded pool capacity"
    );
    CHECK(
        aither_transport_pool_poll(pool, &event)
            && event.id == queued_task_id
            && event.type == AITHER_POOL_EVENT_CANCELLED
            && event.status == AITHER_TRANSPORT_CANCELLED,
        "queued cancellation should produce a terminal event immediately"
    );
    aither_transport_pool_event_dispose(&event);
    CHECK(
        aither_transport_listener_accept(
            listener,
            100,
            1000,
            &unexpected_connection
        ) == AITHER_TRANSPORT_TIMEOUT
            && unexpected_connection == NULL,
        "cancelled queued task must not open a connection"
    );
    CHECK(
        aither_transport_channel_send(server, response, sizeof(response) - 1)
            == AITHER_TRANSPORT_OK,
        "server should release the blocking worker request"
    );
    aither_transport_channel_close(server);
    server = NULL;
    completed = 0;
    deadline = aither_transport_monotonic_ms() + 5000;
    while (!completed && aither_transport_monotonic_ms() < deadline) {
        if (!aither_transport_pool_poll(pool, &event)) {
            continue;
        }
        CHECK(event.id == task_id, "active task event should identify the blocker");
        if (event.type == AITHER_POOL_EVENT_COMPLETED) {
            completed = 1;
        } else {
            CHECK(
                event.type == AITHER_POOL_EVENT_DATA,
                "blocking worker task should only return data before completion"
            );
        }
        aither_transport_pool_event_dispose(&event);
    }
    CHECK(completed, "blocking worker task should complete");
    deadline = aither_transport_monotonic_ms() + 1000;
    do {
        CHECK(
            aither_transport_pool_get_stats(pool, &stats),
            "pool statistics should remain available"
        );
        if (stats.workers_busy == 0) {
            break;
        }
    } while (aither_transport_monotonic_ms() < deadline);
    CHECK(
        stats.workers_busy == 0
            && stats.pool_queued == 0
            && stats.queue_wait_samples == 1,
        "pool statistics should settle after the active task completes"
    );
    /* Blocking wait: an empty pool parks for the full timeout without
     * burning CPU, instead of returning immediately like poll. */
    CHECK(
        aither_transport_pool_wait(pool, 0) == 0,
        "wait with a zero timeout should only check for events"
    );
    {
        uint64_t wait_started = aither_transport_monotonic_ms();
        double cpu_started = process_cpu_ms();
        CHECK(
            aither_transport_pool_wait(pool, 300) == 0,
            "wait on an empty pool should time out without events"
        );
        uint64_t wait_elapsed =
            aither_transport_monotonic_ms() - wait_started;
        double cpu_ms = process_cpu_ms() - cpu_started;
        CHECK(
            wait_elapsed >= 250 && wait_elapsed < 3000,
            "wait should park until its timeout expires"
        );
        CHECK(
            cpu_ms < 100.0,
            "parked wait should not burn CPU like busy-polling"
        );
    }

    /* Blocking wait wakes when a worker enqueues response data. */
    task_id = 0;
    CHECK(
        aither_transport_pool_submit(
            pool,
            "127.0.0.1",
            port,
            request,
            sizeof(request) - 1,
            5000,
            5000,
            sizeof(response_buffer),
            &task_id
        ) == AITHER_POOL_OK,
        "wait wakeup task should submit"
    );
    CHECK(
        aither_transport_listener_accept(listener, 2000, 1000, &server)
            == AITHER_TRANSPORT_OK,
        "listener should accept the wait wakeup request"
    );
    CHECK(
        aither_transport_channel_receive(
            server,
            request_buffer,
            sizeof(request_buffer),
            1000,
            &request_size
        ) == AITHER_TRANSPORT_OK,
        "server should receive the wait wakeup request"
    );
    CHECK(
        aither_transport_channel_send(server, response, sizeof(response) - 1)
            == AITHER_TRANSPORT_OK,
        "server should send the wait wakeup response"
    );
    aither_transport_channel_close(server);
    server = NULL;
    {
        uint64_t wait_started = aither_transport_monotonic_ms();
        CHECK(
            aither_transport_pool_wait(pool, 5000) == 1,
            "wait should wake when response data is enqueued"
        );
        CHECK(
            aither_transport_monotonic_ms() - wait_started < 2000,
            "wait should wake on the event, not on its timeout"
        );
    }
    completed = 0;
    deadline = aither_transport_monotonic_ms() + 5000;
    while (!completed && aither_transport_monotonic_ms() < deadline) {
        if (!aither_transport_pool_wait(pool, 1000)) {
            continue;
        }
        while (aither_transport_pool_poll(pool, &event)) {
            CHECK(event.id == task_id, "waited event should identify the task");
            if (event.type == AITHER_POOL_EVENT_COMPLETED) {
                completed = 1;
            }
            aither_transport_pool_event_dispose(&event);
        }
    }
    CHECK(completed, "waited task should complete");

    /* A queued task reaching its deadline wakes the wait with a terminal
     * event even though no worker signals it. */
    task_id = 0;
    queued_task_id = 0;
    CHECK(
        aither_transport_pool_submit(
            pool,
            "127.0.0.1",
            port,
            request,
            sizeof(request) - 1,
            5000,
            5000,
            sizeof(response_buffer),
            &task_id
        ) == AITHER_POOL_OK,
        "deadline blocker task should submit"
    );
    CHECK(
        aither_transport_listener_accept(listener, 2000, 1000, &server)
            == AITHER_TRANSPORT_OK,
        "listener should accept the deadline blocker request"
    );
    CHECK(
        aither_transport_channel_receive(
            server,
            request_buffer,
            sizeof(request_buffer),
            1000,
            &request_size
        ) == AITHER_TRANSPORT_OK,
        "server should receive the deadline blocker request"
    );
    CHECK(
        aither_transport_pool_submit(
            pool,
            "127.0.0.1",
            port,
            request,
            sizeof(request) - 1,
            5000,
            300,
            sizeof(response_buffer),
            &queued_task_id
        ) == AITHER_POOL_OK,
        "short-deadline task should queue behind the blocker"
    );
    {
        uint64_t wait_started = aither_transport_monotonic_ms();
        CHECK(
            aither_transport_pool_wait(pool, 5000) == 1,
            "wait should wake when a queued task reaches its deadline"
        );
        uint64_t wait_elapsed =
            aither_transport_monotonic_ms() - wait_started;
        CHECK(
            wait_elapsed >= 200 && wait_elapsed < 2000,
            "queued deadline should wake the wait near the deadline"
        );
    }
    CHECK(
        aither_transport_pool_poll(pool, &event)
            && event.id == queued_task_id
            && event.type == AITHER_POOL_EVENT_FAILED
            && event.status == AITHER_TRANSPORT_TIMEOUT,
        "expired queued task should produce a timeout terminal event"
    );
    aither_transport_pool_event_dispose(&event);
    CHECK(
        aither_transport_channel_send(server, response, sizeof(response) - 1)
            == AITHER_TRANSPORT_OK,
        "server should release the deadline blocker request"
    );
    aither_transport_channel_close(server);
    server = NULL;
    completed = 0;
    deadline = aither_transport_monotonic_ms() + 5000;
    while (!completed && aither_transport_monotonic_ms() < deadline) {
        if (!aither_transport_pool_wait(pool, 1000)) {
            continue;
        }
        while (aither_transport_pool_poll(pool, &event)) {
            if (event.id == task_id
                && event.type == AITHER_POOL_EVENT_COMPLETED) {
                completed = 1;
            }
            aither_transport_pool_event_dispose(&event);
        }
    }
    CHECK(completed, "deadline blocker task should complete after release");

    result = 0;

cleanup:
    aither_transport_pool_event_dispose(&event);
    aither_transport_channel_close(server);
    aither_transport_channel_close(unexpected_connection);
    aither_transport_pool_destroy(pool);
    aither_transport_listener_close(listener);
    return result;
}
