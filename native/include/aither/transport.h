#ifndef AITHER_TRANSPORT_H
#define AITHER_TRANSPORT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct aither_transport_channel aither_transport_channel;
typedef struct aither_transport_cancel_token aither_transport_cancel_token;

typedef enum {
    AITHER_TRANSPORT_OK = 0,
    AITHER_TRANSPORT_EOF = 1,
    AITHER_TRANSPORT_INVALID_ARGUMENT = 2,
    AITHER_TRANSPORT_RESOLVE_ERROR = 3,
    AITHER_TRANSPORT_CONNECT_ERROR = 4,
    AITHER_TRANSPORT_IO_ERROR = 5,
    AITHER_TRANSPORT_TIMEOUT = 6,
    AITHER_TRANSPORT_OUT_OF_MEMORY = 7,
    AITHER_TRANSPORT_CANCELLED = 8,
    AITHER_TRANSPORT_RESPONSE_TOO_LARGE = 9
} aither_transport_status;

/* Opens a TCP byte channel; the timeout applies to connect and send operations. */
aither_transport_status aither_transport_tcp_open(
    const char *host,
    uint16_t port,
    uint32_t timeout_ms,
    aither_transport_channel **out_channel
);

/*
 * Opens a stream channel with an overall deadline and optional cancellation.
 * The cancellation token must remain alive until the channel is closed.
 * A zero total timeout disables the deadline when no token is supplied.
 */
aither_transport_status aither_transport_tcp_open_with_options(
    const char *host,
    uint16_t port,
    uint32_t timeout_ms,
    uint32_t total_timeout_ms,
    aither_transport_cancel_token *cancel_token,
    aither_transport_channel **out_channel
);

/* Sends all bytes or returns an error. */
aither_transport_status aither_transport_channel_send(
    aither_transport_channel *channel,
    const uint8_t *data,
    size_t size
);

/* Sends all bytes within the per-operation timeout and channel deadline. */
aither_transport_status aither_transport_channel_send_with_timeout(
    aither_transport_channel *channel,
    const uint8_t *data,
    size_t size,
    uint32_t timeout_ms
);

/* Reads one available chunk; received is zero when EOF is returned. */
aither_transport_status aither_transport_channel_receive(
    aither_transport_channel *channel,
    uint8_t *buffer,
    size_t capacity,
    uint32_t timeout_ms,
    size_t *received
);

/* Closes the socket and releases the channel. */
void aither_transport_channel_close(aither_transport_channel *channel);

/* Requests cancellation and interrupts an attached socket operation. */
void aither_transport_cancel_token_request(
    aither_transport_cancel_token *cancel_token
);

/* Returns monotonic time in milliseconds. */
uint64_t aither_transport_monotonic_ms(void);

const char *aither_transport_status_name(aither_transport_status status);

#ifdef __cplusplus
}
#endif

#endif
