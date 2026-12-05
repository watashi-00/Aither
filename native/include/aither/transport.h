#ifndef AITHER_TRANSPORT_H
#define AITHER_TRANSPORT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct aither_transport_channel aither_transport_channel;

typedef enum {
    AITHER_TRANSPORT_OK = 0,
    AITHER_TRANSPORT_EOF = 1,
    AITHER_TRANSPORT_INVALID_ARGUMENT = 2,
    AITHER_TRANSPORT_RESOLVE_ERROR = 3,
    AITHER_TRANSPORT_CONNECT_ERROR = 4,
    AITHER_TRANSPORT_IO_ERROR = 5,
    AITHER_TRANSPORT_TIMEOUT = 6,
    AITHER_TRANSPORT_OUT_OF_MEMORY = 7
} aither_transport_status;

/* Opens a TCP byte channel; the timeout applies to connect and send operations. */
aither_transport_status aither_transport_tcp_open(
    const char *host,
    uint16_t port,
    uint32_t timeout_ms,
    aither_transport_channel **out_channel
);

/* Sends all bytes or returns an error. */
aither_transport_status aither_transport_channel_send(
    aither_transport_channel *channel,
    const uint8_t *data,
    size_t size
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

const char *aither_transport_status_name(aither_transport_status status);

#ifdef __cplusplus
}
#endif

#endif
