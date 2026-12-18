package io.aither.sdk.runtime;

import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatOptions;
import io.aither.sdk.chat.ChatResponse;
import java.util.Map;
import java.util.Objects;
import java.util.concurrent.CompletableFuture;

/**
 * A resident logical actor with its own instructions and chat history.
 *
 * <p>Chat calls are synchronous unless their method name ends in {@code Async}.
 * Streams are pull-based and may block while waiting for provider output.</p>
 */
public final class Aitheron implements AutoCloseable {
    private final AitherRuntime runtime;
    private final long id;
    private final AitheronConfig configuration;
    private volatile boolean closed;

    Aitheron(AitherRuntime runtime, long id, AitheronConfig configuration) {
        this.runtime = runtime;
        this.id = id;
        this.configuration = configuration;
    }

    /** Returns the Aitheron identifier assigned by the Runtime. */
    public long id() {
        return id;
    }

    /** Returns the host-selected Aitheron name. */
    public String name() {
        return configuration.name();
    }

    /** Returns the system instructions applied to this Aitheron's turns. */
    public String instructions() {
        return configuration.instructions();
    }

    /**
     * Returns the configured context budget for this Aitheron, or {@code null}
     * when no budget is configured.
     */
    public Integer contextBudget() {
        return configuration.contextBudget();
    }

    /**
     * Returns the configured token counter for this Aitheron, or
     * {@code null} when the Runtime-level counter or the fallback estimate
     * applies.
     */
    public TokenCounter tokenCounter() {
        return configuration.tokenCounter();
    }

    /**
     * Returns the configured history compaction policy for this
     * Aitheron, or {@code null} when compaction was not declared.
     */
    public AitheronCompactionConfig compaction() {
        return configuration.compaction();
    }

    /**
     * Returns the configured long-term memory policy for this
     * Aitheron, or {@code null} when memory was not declared.
     */
    public AitheronMemoryConfig memory() {
        return configuration.memory();
    }

    /**
     * Returns the accumulated estimated token usage for this Aitheron, or
     * {@code null} when it cannot be read from the Runtime.
     */
    public Integer contextUsage() {
        Map<String, Object> usage = runtime.contextAitheronUsage(id);
        Object value = usage.get("context_usage");
        return value instanceof Number number ? number.intValue() : null;
    }

    /**
     * Returns the full context budget snapshot for this Aitheron: the
     * budget, accumulated usage and history, the compaction and memory
     * configuration and statistics, recent context events, the
     * configured token counter, and any recorded token counter
     * failures. Keys are the Runtime's snake_case field names, such as
     * {@code context_budget}, {@code compaction_stats}, and
     * {@code token_counter_errors}; optional keys are absent when the
     * Runtime has no value for them.
     */
    public Map<String, Object> contextUsageSnapshot() {
        return runtime.contextAitheronUsage(id);
    }

    /** Sends a user message and returns the completed response. */
    public synchronized ChatResponse chat(ChatMessage message) {
        return chat(message, Map.of());
    }

    /** Sends a user message with provider-specific options. */
    public synchronized ChatResponse chat(ChatMessage message, Map<String, ?> options) {
        ensureOpen();
        return runtime.chatAitheron(id, message, options);
    }

    /** Sends a user message with typed provider-specific options. */
    public synchronized ChatResponse chatWithOptions(
        ChatMessage message,
        ChatOptions options
    ) {
        return chat(message, Objects.requireNonNull(options, "options").asMap());
    }

    /**
     * Submits this Aitheron's next chat turn and completes with its final response.
     * Cancelling the returned future requests cancellation of the native execution.
     *
     * @param message user message for the next turn
     * @return a future completed with the normalized chat response
     */
    public synchronized CompletableFuture<ChatResponse> chatAsync(ChatMessage message) {
        return chatAsync(message, Map.of());
    }

    /**
     * Submits this Aitheron's next chat turn with provider-specific options.
     *
     * @param message user message for the next turn
     * @param options provider-specific generation options
     * @return a future completed with the normalized chat response
     */
    public synchronized CompletableFuture<ChatResponse> chatAsync(
        ChatMessage message,
        Map<String, ?> options
    ) {
        ensureOpen();
        Objects.requireNonNull(message, "message");
        Objects.requireNonNull(options, "options");
        return runtime.chatAitheronAsync(id, message, options);
    }

    /** Submits the next chat turn asynchronously with provider-specific options. */
    public synchronized CompletableFuture<ChatResponse> chatWithOptionsAsync(
        ChatMessage message,
        ChatOptions options
    ) {
        return chatAsync(message, Objects.requireNonNull(options, "options").asMap());
    }

    /**
     * Opens a pull-based stream for this Aitheron's next chat turn.
     *
     * @param message user message for the next turn
     * @return the stream of response events
     */
    public ChatStream chatStream(ChatMessage message) {
        return chatStream(message, Map.of());
    }

    /**
     * Opens a pull-based stream with provider-specific generation options.
     *
     * @param message user message for the next turn
     * @param options provider-specific generation options
     * @return the stream of response events
     */
    public ChatStream chatStream(ChatMessage message, Map<String, ?> options) {
        ensureOpen();
        return runtime.openAitheronChatStream(id, message, options);
    }

    /**
     * Opens a pull-based stream with typed provider-specific options.
     * Reading from the returned stream may block.
     */
    public ChatStream chatStreamWithOptions(ChatMessage message, ChatOptions options) {
        return chatStream(message, Objects.requireNonNull(options, "options").asMap());
    }

    /**
     * Runs a bounded agent loop for this Aitheron's next turn.
     *
     * <p>History commits only when the run completes; a stopped run
     * leaves resident history untouched and returns the partial
     * transcript in the result.</p>
     *
     * @param message user message for the next turn
     * @param options bounded agent run policy
     * @return the terminal run result
     */
    public synchronized AgentRunResult run(
        ChatMessage message,
        AgentRunOptions options
    ) {
        try (AgentStream stream = agentStream(message, options)) {
            while (stream.hasNext()) {
                AgentEvent event = stream.next();
                if (event.type().equals("completed")
                    || event.type().equals("stopped")) {
                    return event.result();
                }
            }
            throw new IllegalStateException(
                "Aitheron agent stream ended without a terminal event");
        }
    }

    /** Runs a bounded agent loop with default options. */
    public synchronized AgentRunResult run(ChatMessage message) {
        return run(message, AgentRunOptions.defaults());
    }

    /**
     * Opens a pull-based stream of agent step events for the next turn.
     *
     * @param message user message for the next turn
     * @param options bounded agent run policy
     * @return the stream of step events
     */
    public AgentStream agentStream(
        ChatMessage message,
        AgentRunOptions options
    ) {
        ensureOpen();
        Objects.requireNonNull(message, "message");
        Objects.requireNonNull(options, "options");
        return runtime.openAitheronAgentStream(id, message, options);
    }

    /**
     * Explicitly writes one long-term memory fact for this Aitheron.
     * This is the only way memory is written: chat turns are never
     * remembered silently. Remembering the same fact again upserts the
     * same document instead of duplicating it.
     *
     * @param text the fact to remember; must not be blank
     * @return the deterministic memory document ID
     */
    public synchronized String remember(String text) {
        ensureOpen();
        Objects.requireNonNull(text, "text");
        if (text.isBlank()) {
            throw new IllegalArgumentException(
                "memory text must be a non-empty string");
        }
        return runtime.rememberAitheron(id, text);
    }

    /** Clears this Aitheron's retained conversation history. */
    public synchronized void clearHistory() {
        ensureOpen();
        runtime.clearAitheronHistory(id);
    }

    @Override
    public synchronized void close() {
        if (closed) {
            return;
        }
        try {
            runtime.cancelAitheronStreams(id);
            runtime.destroyAitheron(id);
        } finally {
            closed = true;
            runtime.releaseAitheronStreamTokens(id);
        }
    }

    private void ensureOpen() {
        if (closed) {
            throw new IllegalStateException("Aitheron has been closed");
        }
    }
}
