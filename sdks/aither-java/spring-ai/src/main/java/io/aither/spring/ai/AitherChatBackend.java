package io.aither.spring.ai;

import io.aither.sdk.chat.ChatEventStream;
import io.aither.sdk.chat.ChatMessage;
import java.util.List;
import java.util.Map;

interface AitherChatBackend {
    io.aither.sdk.chat.ChatResponse chat(List<ChatMessage> messages, Map<String, Object> options);

    ChatEventStream stream(List<ChatMessage> messages, Map<String, Object> options);
}
