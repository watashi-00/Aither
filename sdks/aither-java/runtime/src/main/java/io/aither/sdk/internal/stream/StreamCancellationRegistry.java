package io.aither.sdk.internal.stream;

import io.aither.sdk.error.AitherErrorCode;
import io.aither.sdk.error.AitherException;
import io.aither.sdk.runtime.Aitheron;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.atomic.AtomicLong;
import java.util.function.LongConsumer;
import java.util.function.LongSupplier;

/** Internal ownership and cancellation tracking for native chat streams. */
public final class StreamCancellationRegistry {
    private static final long MAX_EXACT_LUA_INTEGER = (1L << 53) - 1;
    private final Object lock = new Object();
    private final AtomicLong nextHandle = new AtomicLong(1);
    private final LongSupplier createToken;
    private final LongConsumer cancelToken;
    private final LongConsumer destroyToken;
    private final Map<Long, TokenEntry> tokensByAgent = new LinkedHashMap<>();
    private final Set<Long> closingAgents = new HashSet<>();
    private boolean closing;

    /**
     * Creates a registry backed by the native stream-token operations.
     *
     * @param createToken native token creation operation
     * @param cancelToken native token cancellation operation
     * @param destroyToken native token destruction operation
     */
    public StreamCancellationRegistry(
        LongSupplier createToken,
        LongConsumer cancelToken,
        LongConsumer destroyToken
    ) {
        this.createToken = createToken;
        this.cancelToken = cancelToken;
        this.destroyToken = destroyToken;
    }

    /**
     * Creates and associates a cancellation token with an Agent or Runtime.
     *
     * @param agentId owning Agent identifier, or zero for the Runtime
     * @return opaque token identifier used by the Lua transport registry
     */
    public long create(long agentId) {
        long nativeToken = createToken.getAsLong();
        long tokenId = nextHandle.getAndIncrement();
        if (nativeToken == 0 || tokenId <= 0 || tokenId > MAX_EXACT_LUA_INTEGER) {
            if (nativeToken != 0) {
                destroyToken.accept(nativeToken);
            }
            throw new AitherException(
                AitherErrorCode.INTERNAL_ERROR, "Could not allocate a stream cancellation handle");
        }
        synchronized (lock) {
            if (closing || (agentId != 0 && closingAgents.contains(agentId))) {
                destroyToken.accept(nativeToken);
                throw new AitherException(AitherErrorCode.RUNTIME_CLOSED, 
                    closing ? "Runtime is closing" : "Agent is closing"
                );
            }
            tokensByAgent.put(tokenId, new TokenEntry(nativeToken, agentId));
        }
        return tokenId;
    }

    /**
     * Returns the native token pointer held behind an opaque identifier.
     *
     * @param tokenId opaque token identifier
     * @return native cancellation token pointer
     */
    public long nativeHandle(long tokenId) {
        synchronized (lock) {
            TokenEntry entry = tokensByAgent.get(tokenId);
            if (entry == null) {
                throw new AitherException(
                    AitherErrorCode.RUNTIME_CLOSED, "Stream cancellation handle is no longer active");
            }
            return entry.nativeHandle();
        }
    }

    /** Returns the opaque identifiers associated with one Aitheron. */
    public List<Long> tokensForAgent(long agentId) {
        synchronized (lock) {
            List<Long> tokens = new ArrayList<>();
            for (Map.Entry<Long, TokenEntry> entry : tokensByAgent.entrySet()) {
                if (entry.getValue().ownerId() == agentId) {
                    tokens.add(entry.getKey());
                }
            }
            return List.copyOf(tokens);
        }
    }

    /**
     * Returns whether the token is still tracked.
     *
     * @param token opaque cancellation token identifier
     * @return whether the token is tracked
     */
    public boolean contains(long token) {
        synchronized (lock) {
            return tokensByAgent.containsKey(token);
        }
    }

    /**
     * Requests cancellation for a tracked token.
     *
     * @param token opaque cancellation token identifier
     */
    public void cancel(long token) {
        synchronized (lock) {
            TokenEntry entry = tokensByAgent.get(token);
            if (entry != null) {
                cancelToken.accept(entry.nativeHandle());
            }
        }
    }

    /**
     * Releases a completed token unless Runtime shutdown has begun.
     *
     * @param token opaque cancellation token identifier
     */
    public void finish(long token) {
        synchronized (lock) {
            TokenEntry entry = closing ? null : tokensByAgent.remove(token);
            if (entry != null) {
                destroyToken.accept(entry.nativeHandle());
            }
        }
    }

    /**
     * Marks an Agent as closing and cancels its tracked stream tokens.
     *
     * @param agentId Agent identifier
     */
    public void cancelAgent(long agentId) {
        synchronized (lock) {
            closingAgents.add(agentId);
            for (TokenEntry entry : tokensByAgent.values()) {
                if (entry.ownerId() == agentId) {
                    cancelToken.accept(entry.nativeHandle());
                }
            }
        }
    }

    /**
     * Releases the tokens owned by a closed Agent.
     *
     * @param agentId Agent identifier
     */
    public void releaseAgent(long agentId) {
        synchronized (lock) {
            if (!closing) {
                Iterator<Map.Entry<Long, TokenEntry>> tokens =
                    tokensByAgent.entrySet().iterator();
                while (tokens.hasNext()) {
                    Map.Entry<Long, TokenEntry> entry = tokens.next();
                    if (entry.getValue().ownerId() == agentId) {
                        destroyToken.accept(entry.getValue().nativeHandle());
                        tokens.remove();
                    }
                }
            }
            closingAgents.remove(agentId);
        }
    }

    /**
     * Marks the Runtime as closing and requests cancellation of all tokens.
     *
     * @param markRuntimeClosing updates the owning Runtime's closing state
     */
    public void cancelAll(Runnable markRuntimeClosing) {
        synchronized (lock) {
            closing = true;
            markRuntimeClosing.run();
            for (TokenEntry entry : tokensByAgent.values()) {
                cancelToken.accept(entry.nativeHandle());
            }
        }
    }

    /** Releases all remaining native tokens after Runtime shutdown. */
    public void releaseAll() {
        synchronized (lock) {
            for (TokenEntry entry : tokensByAgent.values()) {
                destroyToken.accept(entry.nativeHandle());
            }
            tokensByAgent.clear();
            closingAgents.clear();
        }
    }

    private record TokenEntry(long nativeHandle, long ownerId) {}
}
