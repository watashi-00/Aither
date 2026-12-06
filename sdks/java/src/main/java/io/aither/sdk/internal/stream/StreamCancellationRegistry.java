package io.aither.sdk.internal.stream;

import java.util.HashSet;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Set;
import java.util.function.LongConsumer;
import java.util.function.LongSupplier;

/** Internal ownership and cancellation tracking for native chat streams. */
public final class StreamCancellationRegistry {
    private final Object lock = new Object();
    private final LongSupplier createToken;
    private final LongConsumer cancelToken;
    private final LongConsumer destroyToken;
    private final Map<Long, Long> tokensByAgent = new LinkedHashMap<>();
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
     * @return native cancellation token
     */
    public long create(long agentId) {
        long token = createToken.getAsLong();
        synchronized (lock) {
            if (closing || (agentId != 0 && closingAgents.contains(agentId))) {
                destroyToken.accept(token);
                throw new IllegalStateException(
                    closing ? "Runtime is closing" : "Agent is closing"
                );
            }
            tokensByAgent.put(token, agentId);
        }
        return token;
    }

    /**
     * Returns whether the token is still tracked.
     *
     * @param token native cancellation token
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
     * @param token native cancellation token
     */
    public void cancel(long token) {
        synchronized (lock) {
            if (tokensByAgent.containsKey(token)) {
                cancelToken.accept(token);
            }
        }
    }

    /**
     * Releases a completed token unless Runtime shutdown has begun.
     *
     * @param token native cancellation token
     */
    public void finish(long token) {
        synchronized (lock) {
            if (!closing && tokensByAgent.remove(token) != null) {
                destroyToken.accept(token);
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
            for (Map.Entry<Long, Long> entry : tokensByAgent.entrySet()) {
                if (entry.getValue() == agentId) {
                    cancelToken.accept(entry.getKey());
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
                Iterator<Map.Entry<Long, Long>> tokens = tokensByAgent.entrySet().iterator();
                while (tokens.hasNext()) {
                    Map.Entry<Long, Long> entry = tokens.next();
                    if (entry.getValue() == agentId) {
                        destroyToken.accept(entry.getKey());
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
            for (long token : tokensByAgent.keySet()) {
                cancelToken.accept(token);
            }
        }
    }

    /** Releases all remaining native tokens after Runtime shutdown. */
    public void releaseAll() {
        synchronized (lock) {
            for (long token : tokensByAgent.keySet()) {
                destroyToken.accept(token);
            }
            tokensByAgent.clear();
            closingAgents.clear();
        }
    }
}
