package io.aither.sdk.chat;

import org.jspecify.annotations.Nullable;

/**
 * A normalized response returned by a chat provider.
 *
 * <p>When the request used a {@code response_format} option, {@code parsed}
 * carries the response content validated against that JSON Schema. The
 * textual assistant content in {@code message} remains available for
 * compatibility. Parsed values are JSON-derived: objects map to
 * {@code Map<String, ?>}, arrays to {@code List<?>}, and scalars to
 * {@code String}, {@code Double}, or {@code Boolean}. It is {@code null}
 * when no structured output was requested or the provider did not return
 * parsed content.</p>
 *
 * @param message assistant message
 * @param model provider model identifier
 * @param finishReason provider finish reason, when available
 * @param usage token usage, when available
 * @param parsed schema-validated structured output, when available
 */
public record ChatResponse(
    ChatMessage message,
    String model,
    @Nullable String finishReason,
    @Nullable ChatUsage usage,
    @Nullable Object parsed
) {}
