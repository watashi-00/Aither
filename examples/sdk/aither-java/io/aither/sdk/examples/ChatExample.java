package io.aither.sdk.examples;

import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatStreamEvent;
import io.aither.sdk.runtime.AitherRuntime;
import io.aither.sdk.runtime.ChatStream;
import java.util.List;

public final class ChatExample {
    public static void main(String[] args) {
        String input = args.length == 0 ? "Say hello briefly." : String.join(" ", args);

        try (AitherRuntime runtime = AitherRuntime.builder()
            .chatProvider("ollama", "llama3.2:latest")
            .timeoutSeconds(90)
            .build()
            .start()) {
            try (ChatStream stream = runtime.chatStream(
                List.of(ChatMessage.user(input))
            )) {
                for (ChatStreamEvent event : stream) {
                    if (event.type().equals("delta")) {
                        System.out.print(event.content());
                    } else if (event.type().equals("completed")) {
                        System.out.println("\nModel: " + event.response().model());
                    }
                }
            }
        }
    }
}
