#include "aither/transport.h"
#include "aither/transport_cancel.h"

#include <stdio.h>
#include <string.h>

#define CHECK(condition, message) \
    do { \
        if (!(condition)) { \
            fprintf(stderr, "transport_test:%d: %s\n", __LINE__, message); \
            goto cleanup; \
        } \
    } while (0)

int main(void)
{
    aither_transport_listener *listener = NULL;
    aither_transport_channel *client = NULL;
    aither_transport_channel *server = NULL;
    aither_transport_cancel_token *cancel_token = NULL;
    int result = 1;
    uint16_t port = 0;
    uint8_t buffer[32];
    size_t received = 0;
    const uint8_t request[] = "ping";
    const uint8_t response[] = "pong";

    CHECK(
        aither_transport_tcp_open(NULL, 1, 100, &client)
            == AITHER_TRANSPORT_INVALID_ARGUMENT,
        "invalid TCP-open arguments must be rejected"
    );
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
    CHECK(
        aither_transport_listener_accept(listener, 1, 1000, &server)
            == AITHER_TRANSPORT_TIMEOUT
            && server == NULL,
        "accept should time out when no connection is pending"
    );

    CHECK(
        aither_transport_tcp_open_with_options(
            "127.0.0.1",
            port,
            1000,
            3000,
            NULL,
            &client
        ) == AITHER_TRANSPORT_OK,
        "TCP client should connect to the listener"
    );
    CHECK(
        aither_transport_listener_accept(listener, 1000, 1000, &server)
            == AITHER_TRANSPORT_OK,
        "listener should accept the TCP client"
    );
    CHECK(
        aither_transport_channel_send(client, request, sizeof(request) - 1)
            == AITHER_TRANSPORT_OK,
        "client should send data"
    );
    CHECK(
        aither_transport_channel_receive(
            server,
            buffer,
            sizeof(buffer),
            1000,
            &received
        ) == AITHER_TRANSPORT_OK
            && received == sizeof(request) - 1
            && memcmp(buffer, request, received) == 0,
        "server should receive the client's data"
    );
    CHECK(
        aither_transport_channel_send(server, response, sizeof(response) - 1)
            == AITHER_TRANSPORT_OK,
        "server should send data"
    );
    CHECK(
        aither_transport_channel_receive(
            client,
            buffer,
            sizeof(buffer),
            1000,
            &received
        ) == AITHER_TRANSPORT_OK
            && received == sizeof(response) - 1
            && memcmp(buffer, response, received) == 0,
        "client should receive the server's data"
    );
    CHECK(
        aither_transport_channel_receive(
            client,
            buffer,
            sizeof(buffer),
            10,
            &received
        ) == AITHER_TRANSPORT_TIMEOUT
            && received == 0,
        "receive should enforce its operation timeout"
    );
    aither_transport_channel_close(client);
    client = NULL;

    cancel_token = aither_transport_cancel_token_create();
    CHECK(cancel_token != NULL, "cancellation token should allocate");
    aither_transport_cancel_token_request(cancel_token);
    CHECK(
        aither_transport_tcp_open_with_options(
            "127.0.0.1",
            port,
            100,
            1000,
            cancel_token,
            &client
        ) == AITHER_TRANSPORT_CANCELLED
            && client == NULL,
        "pre-cancelled TCP open should return cancellation"
    );
    result = 0;

cleanup:
    aither_transport_channel_close(server);
    aither_transport_channel_close(client);
    aither_transport_listener_close(listener);
    aither_transport_cancel_token_destroy(cancel_token);
    return result;
}
