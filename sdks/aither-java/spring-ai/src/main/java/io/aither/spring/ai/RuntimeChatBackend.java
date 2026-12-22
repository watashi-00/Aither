package io.aither.spring.ai;

import io.aither.sdk.chat.ChatEventStream;
import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatOptions;
import io.aither.sdk.runtime.AitherRuntime;
import java.util.List;
import java.util.Map;
import java.util.Objects;

final class RuntimeChatBackend implements AitherChatBackend {
    private final AitherRuntime runtime;

    public RuntimeChatBackend(AitherRuntime runtime) {
        this.runtime = Objects.requireNonNull(runtime, "runtime");
    }

    @Override
    public io.aither.sdk.chat.ChatResponse chat(
        List<ChatMessage> messages,
        Map<String, Object> options
    ) {
        return runtime.chat(messages, ChatOptions.builder().options(options).build());
    }

    @Override
    public ChatEventStream stream(
        List<ChatMessage> messages,
        Map<String, Object> options
    ) {
        return runtime.chatStream(messages, ChatOptions.builder().options(options).build());
    }
}
