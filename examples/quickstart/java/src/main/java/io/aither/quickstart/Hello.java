package io.aither.quickstart;

import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatResponse;
import io.aither.sdk.runtime.AitherRuntime;
import io.aither.sdk.runtime.AitherTool;
import io.aither.sdk.testing.FakeProvider;
import java.util.List;
import java.util.Map;

/**
 * First success with no API key and no Ollama: the scripted
 * fake provider drives the same Runtime tool loop a real provider would.
 * Swap {@code FakeProvider.chat(...)} for
 * {@code .chatProvider("ollama", "llama3.2:latest")} to talk to a model;
 * nothing else in this file changes.
 */
public final class Hello {

    private Hello() {}

    public static String run() {
        AitherTool getWeather = AitherTool.builder("get_weather")
            .description("Get the current temperature for a city")
            .inputSchema(Map.of(
                "type", "object",
                "properties", Map.of("city", Map.of("type", "string")),
                "required", List.of("city")))
            .handler(arguments -> "18°C")
            .build();

        try (AitherRuntime runtime = AitherRuntime.builder()
                .chatProvider(FakeProvider.chat(List.of(
                    FakeProvider.toolCall(
                        "get_weather", Map.of("city", "Springfield")),
                    FakeProvider.respond("It is 18°C in Springfield."))))
                .tool(getWeather)
                .build()
                .start()) {
            ChatResponse response = runtime.chat(List.of(
                ChatMessage.user("What is the weather in Springfield?")));
            return String.valueOf(response.message().content());
        }
    }

    public static void main(String[] args) {
        System.out.println(run());
    }
}
