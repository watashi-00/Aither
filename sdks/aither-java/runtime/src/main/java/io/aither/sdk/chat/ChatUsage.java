package io.aither.sdk.chat;

import org.jspecify.annotations.Nullable;

/**
 * Token counts reported by a chat provider.
 *
 * @param promptTokens number of prompt tokens, when supplied by the provider
 * @param completionTokens number of completion tokens, when supplied by the provider
 * @param totalTokens total token count, when supplied by the provider
 */
public record ChatUsage(@Nullable Long promptTokens, @Nullable Long completionTokens, @Nullable Long totalTokens) {}
