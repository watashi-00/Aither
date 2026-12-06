#include "aither/transport.h"
#include "aither/transport_pool.h"

#include <stdio.h>
#include <string.h>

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
    aither_transport_pool *pool = NULL;
    int result = 1;
    uint16_t port = 0;
    uint64_t task_id = 0;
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
            1000,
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
    result = 0;

cleanup:
    aither_transport_pool_event_dispose(&event);
    aither_transport_channel_close(server);
    aither_transport_pool_destroy(pool);
    aither_transport_listener_close(listener);
    return result;
}
