package io.aither.sdk.chat;

/**
 * A streamed content delta or the final normalized chat response.
 *
 * @param type event type: {@code delta}, {@code reasoning_delta}, or
 *     {@code completed}
 * @param content incremental text for {@code delta} events, reasoning
 *     text for {@code reasoning_delta} events (never user-visible text)
 * @param response final response for {@code completed} events
 */
public record ChatStreamEvent(String type, String content, ChatResponse response) {}
