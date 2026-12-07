package io.aither.sdk.chat;

/**
 * A normalized response returned by a chat provider.
 *
 * @param message assistant message
 * @param model provider model identifier
 * @param finishReason provider finish reason, when available
 * @param usage token usage, when available
 */
public record ChatResponse(
    ChatMessage message,
    String model,
    String finishReason,
    ChatUsage usage
) {}
