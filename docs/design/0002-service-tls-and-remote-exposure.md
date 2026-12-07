# ADR 0002: TLS and remote access to the HTTP service

- Status: Proposed
- Date: 2026-12-07
- Scope: Java service client and service deployment guidance

## Context

The service currently listens on loopback for VM deployments and requires a
loopback `Host` value containing the exact service port. The supplied Docker
deployment binds inside the container and publishes the host port on loopback.
The native transport implements TLS for outbound connections only; the service
listener is plain TCP. `AitherClient` currently accepts `http` URIs only.

Remote use therefore needs a clear TLS termination point without weakening
the service's existing host validation or exposing an unauthenticated listener.

## Decision

Recommend **TLS at a trusted reverse proxy** for this milestone. Do not add a
TLS server listener or non-loopback VM bind in this change.

The VM deployment keeps the Aither service on its loopback listener. A
reverse proxy terminates HTTPS, forwards to the HTTP endpoint, and rewrites the
upstream `Host` header to `127.0.0.1:<service-port>` (or another currently
accepted loopback name with the exact port). For Docker, the service binds
inside its container network; Compose publishes the backend port on host
loopback only, and the proxy reaches it over the private Compose network while
rewriting `Host` to the accepted loopback value. The service bearer token
remains required for protected routes. The proxy must not expose the backend
listener directly.

The Java client may accept `https` service URIs and use the JDK's standard
certificate and hostname verification. An optional caller-supplied
`SSLContext` may support private trust roots; there is no trust-all mode and
hostname verification cannot be disabled. Sending a bearer token is allowed
only over HTTPS or to a loopback HTTP endpoint. Continue rejecting bearer
tokens over non-loopback plaintext HTTP.

Document a reverse-proxy and Compose example with HTTPS at the proxy, a
file-backed service token, and a backend port published only on host loopback.
Keep the warning in
`docs/service.md` that the service must not be exposed directly to an
untrusted network. A later listener-TLS proposal is a separate decision and
must define certificate/key handling, minimum TLS version, allowed hosts,
bind policy, and fail-closed behavior before implementation.

## Alternatives considered

1. **TLS in the service listener now.** Provides end-to-end encryption to the
   service but expands native transport, certificate lifecycle, and bind
   policy scope. It is not required for a proxy-terminated first release.
2. **TLS at a trusted reverse proxy (recommended).** Uses established proxy
   certificate handling and limits backend publication to host loopback.
   Requires correct upstream `Host` rewriting and trusted proxy configuration.
3. **Continue HTTP only.** Avoids TLS work but does not support a remote
   Java client securely.

## Consequences and contract impact

- `AitherClient.Builder.serviceUri` gains HTTPS support without changing the
  service's HTTP protocol or listener behavior.
- `docs/service.md` gains a supported proxy topology but retains the direct
  exposure warning.
- No new public service routes or server-side TLS environment variables are
  introduced.
- `AitherClient` must not silently downgrade HTTPS or allow insecure
  certificate/hostname verification.

## Test plan

- Start a local HTTPS test endpoint with a test certificate and verify normal
  trust succeeds only when the relevant trust root is configured.
- Verify unknown certificates and hostname mismatches fail.
- Verify bearer tokens are rejected for non-loopback `http` URIs and accepted
  for HTTPS and loopback HTTP.
- Verify the documented proxy's upstream `Host` rewriting satisfies current
  host validation and that the backend is not published remotely.
- Add configuration tests proving TLS cannot be disabled through an insecure
  client option.

## References

- [Service deployment and contract](../service.md)
- [Java SDK guide](../../sdks/aither-java/README.md)
- [Native TCP/TLS transport](../../native/src/tcp.c)
