#ifndef AITHER_TRANSPORT_H
#define AITHER_TRANSPORT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct aither_transport_channel aither_transport_channel;
typedef struct aither_transport_listener aither_transport_listener;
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
    AITHER_TRANSPORT_RESPONSE_TOO_LARGE = 9,
    AITHER_TRANSPORT_TLS_ERROR = 10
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

/*
 * Opens a TLS channel with peer/hostname verification, an overall deadline,
 * and optional cancellation. The token must remain alive until close.
 */
aither_transport_status aither_transport_tls_open_with_options(
    const char *host,
    uint16_t port,
    uint32_t timeout_ms,
    uint32_t total_timeout_ms,
    aither_transport_cancel_token *cancel_token,
    aither_transport_channel **out_channel
);

/*
 * Upgrades an already connected plain TCP channel to TLS in place, for
 * protocols that negotiate TLS after connecting (for example the
 * PostgreSQL SSLRequest exchange). The caller owns any plain bytes sent
 * or received before the upgrade; no TLS session may be attached yet.
 *
 * When verify_peer is non-zero the peer certificate is verified and the
 * host name or IP address is checked against it, as in
 * aither_transport_tls_open_with_options. When verify_peer is zero no
 * certificate or host name verification is performed. Either way SNI is
 * sent when host is not an IP address. A non-NULL ca_file loads that PEM
 * file as the only trust anchor in a dedicated context and fails with
 * AITHER_TRANSPORT_TLS_ERROR when it cannot be loaded; with a NULL
 * ca_file the default trust paths are used.
 *
 * A zero timeout_ms uses the channel timeout. The handshake also honors
 * the channel deadline and cancellation token. On failure no TLS
 * session is left attached to the channel.
 */
aither_transport_status aither_transport_channel_start_tls(
    aither_transport_channel *channel,
    const char *host,
    int verify_peer,
    const char *ca_file,
    uint32_t timeout_ms
);

/*
 * Writes the RFC 5929 tls-server-end-point channel binding value for the
 * channel TLS session: the hash of the peer certificate with the
 * certificate signature hash, or SHA-256 when that hash is MD5 or SHA-1.
 * Returns AITHER_TRANSPORT_INVALID_ARGUMENT when the channel has no TLS
 * session or the output buffer is too small; out_size always receives
 * the binding length when it is non-NULL.
 */
aither_transport_status aither_transport_channel_tls_channel_binding(
    aither_transport_channel *channel,
    uint8_t *out,
    size_t out_capacity,
    size_t *out_size
);

/* Opens a TCP listener on the given host and port. Port zero selects an ephemeral port. */
aither_transport_status aither_transport_tcp_listen(
    const char *host,
    uint16_t port,
    int backlog,
    aither_transport_listener **out_listener
);

/* Accepts one connection; timeout is returned as AITHER_TRANSPORT_TIMEOUT. */
aither_transport_status aither_transport_listener_accept(
    aither_transport_listener *listener,
    uint32_t wait_timeout_ms,
    uint32_t channel_timeout_ms,
    aither_transport_channel **out_channel
);

/* Returns the listener's bound port, including an OS-selected ephemeral port. */
aither_transport_status aither_transport_listener_port(
    aither_transport_listener *listener,
    uint16_t *out_port
);

/* Closes the listener and releases its resources. */
void aither_transport_listener_close(aither_transport_listener *listener);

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

/* Reads available TCP data without waiting; TIMEOUT means no data is ready. */
aither_transport_status aither_transport_channel_try_receive(
    aither_transport_channel *channel,
    uint8_t *buffer,
    size_t capacity,
    size_t *received
);

/* Closes the socket and releases the channel. */
void aither_transport_channel_close(aither_transport_channel *channel);

/* Requests cancellation and interrupts an attached socket operation. */
void aither_transport_cancel_token_request(
    aither_transport_cancel_token *cancel_token
);

/* Returns whether cancellation was requested for the token. */
int aither_transport_cancel_token_is_cancelled(
    aither_transport_cancel_token *cancel_token
);

/* Returns monotonic time in milliseconds. */
uint64_t aither_transport_monotonic_ms(void);

const char *aither_transport_status_name(aither_transport_status status);

#ifdef __cplusplus
}
#endif

#endif
