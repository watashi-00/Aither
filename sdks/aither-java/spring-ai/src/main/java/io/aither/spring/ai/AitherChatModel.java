package io.aither.spring.ai;

import io.aither.sdk.chat.ChatEventStream;
import io.aither.sdk.chat.ChatMessage;
import io.aither.sdk.chat.ChatStreamEvent;
import io.aither.sdk.error.AitherErrorCode;
import io.aither.sdk.error.AitherException;
import io.aither.sdk.runtime.AitherRuntime;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import org.springframework.ai.chat.messages.AbstractMessage;
import org.springframework.ai.chat.messages.AssistantMessage;
import org.springframework.ai.chat.messages.Message;
import org.springframework.ai.chat.messages.SystemMessage;
import org.springframework.ai.chat.messages.ToolResponseMessage;
import org.springframework.ai.chat.messages.UserMessage;
import org.springframework.ai.chat.messages.part.MessagePart;
import org.springframework.ai.chat.messages.part.TextPart;
import org.springframework.ai.chat.messages.part.ToolResultPart;
import org.springframework.ai.chat.metadata.ChatGenerationMetadata;
import org.springframework.ai.chat.metadata.ChatResponseMetadata;
import org.springframework.ai.chat.metadata.DefaultUsage;
import org.springframework.ai.chat.model.ChatModel;
import org.springframework.ai.chat.model.ChatResponse;
import org.springframework.ai.chat.model.Generation;
import org.springframework.ai.chat.prompt.ChatOptions;
import org.springframework.ai.chat.prompt.Prompt;
import reactor.core.publisher.Flux;
import reactor.core.publisher.SynchronousSink;
import reactor.core.scheduler.Schedulers;

/** Spring AI stateless chat adapter backed by the embedded Aither Runtime. */
public final class AitherChatModel implements ChatModel {
    private final AitherChatBackend backend;
    private final String model;
    private final AitherChatOptions options;

    /**
     * Creates a chat model using a started, context-owned Runtime.
     *
     * @param runtime the borrowed embedded Runtime
     * @param model configured chat model name
     * @param defaultOptions configured provider and generation options
     */
    public AitherChatModel(
        AitherRuntime runtime,
        String model,
        Map<String, ?> defaultOptions
    ) {
        this(new RuntimeChatBackend(requireStarted(runtime)), model, defaultOptions);
    }

    AitherChatModel(
        AitherChatBackend backend,
        String model,
        Map<String, ?> defaultOptions
    ) {
        this.backend = Objects.requireNonNull(backend, "backend");
        if (model == null || model.isBlank()) {
            throw new IllegalArgumentException("Aither chat model must be configured");
        }
        this.model = model;
        this.options = AitherChatOptions.configured(model, defaultOptions);
        this.options.toRuntimeOptions(model);
    }

    @Override
    public ChatOptions getOptions() {
        return options;
    }

    @Override
    public ChatResponse call(Prompt prompt) {
        Objects.requireNonNull(prompt, "prompt");
        List<ChatMessage> messages = toAitherMessages(prompt.getInstructions());
        Map<String, Object> requestOptions = toRuntimeOptions(prompt.getOptions());
        try {
            return toSpringResponse(backend.chat(messages, requestOptions));
        } catch (RuntimeException failure) {
            throw AitherModelErrors.map(failure);
        }
    }

    @Override
    public Flux<ChatResponse> stream(Prompt prompt) {
        Objects.requireNonNull(prompt, "prompt");
        List<ChatMessage> messages = toAitherMessages(prompt.getInstructions());
        Map<String, Object> requestOptions = toRuntimeOptions(prompt.getOptions());
        return Flux.defer(() ->
            Flux.using(
                () -> Objects.requireNonNull(
                    backend.stream(messages, requestOptions),
                    "Aither backend returned no chat stream"
                ),
                stream -> Flux.<ChatResponse, Boolean>generate(
                    () -> false,
                    (completionEmitted, sink) ->
                        generateNext(stream, completionEmitted, sink)
                ),
                ChatEventStream::close
            ).subscribeOn(Schedulers.boundedElastic())
                .onErrorMap(failure -> failure instanceof RuntimeException runtimeFailure
                    ? AitherModelErrors.map(runtimeFailure)
                    : failure)
        );
    }

    private boolean generateNext(
        ChatEventStream stream,
        boolean completionEmitted,
        SynchronousSink<ChatResponse> sink
    ) {
        if (completionEmitted) {
            sink.complete();
            return true;
        }
        try {
            if (!stream.hasNext()) {
                sink.complete();
                return true;
            }
            ChatStreamEvent event = stream.next();
            if (event == null || event.type() == null) {
                throw new AitherException(
                    AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Aither stream returned an invalid event");
            }
            if (event.type() == ChatStreamEvent.Type.REASONING_DELTA) {
                // Reasoning is not user-visible text; Spring AI has no
                // distinct channel for it here, so it is not emitted.
                return false;
            }
            if (event.type() == ChatStreamEvent.Type.DELTA) {
                if (event.content() == null) {
                    throw new AitherException(
                        AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Aither stream returned an empty delta");
                }
                sink.next(deltaResponse(event.content()));
                return false;
            }
            if (event.type() == ChatStreamEvent.Type.COMPLETED) {
                sink.next(completionResponse(event.response()));
                return true;
            }
            throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Aither stream returned an unsupported event type: " + event.type()
            );
        } catch (RuntimeException failure) {
            sink.error(failure);
            return true;
        }
    }

    private Map<String, Object> toRuntimeOptions(ChatOptions promptOptions) {
        if (promptOptions == null) {
            return options.toRuntimeOptions(model);
        }
        if (promptOptions instanceof AitherChatOptions aitherOptions) {
            return aitherOptions.toRuntimeOptions(model);
        }
        AitherChatOptions.Builder builder = AitherChatOptions.builder();
        if (promptOptions.getModel() != null
            && !model.equals(promptOptions.getModel())) {
            throw new IllegalArgumentException(
                "Aither request options cannot change the configured chat model"
            );
        }
        return builder
            .model(promptOptions.getModel())
            .frequencyPenalty(promptOptions.getFrequencyPenalty())
            .maxTokens(promptOptions.getMaxTokens())
            .presencePenalty(promptOptions.getPresencePenalty())
            .stopSequences(promptOptions.getStopSequences())
            .temperature(promptOptions.getTemperature())
            .topK(promptOptions.getTopK())
            .topP(promptOptions.getTopP())
            .build()
            .toRuntimeOptions(model);
    }

    private ChatResponse toSpringResponse(io.aither.sdk.chat.ChatResponse response) {
        Objects.requireNonNull(response, "Aither returned no chat response");
        if (response.message() == null) {
            throw new AitherException(
                AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Aither returned a non-text assistant message");
        }
        String content = response.message().textContent();
        ChatGenerationMetadata generationMetadata =
            ChatGenerationMetadata.builder().finishReason(response.finishReason()).build();
        Generation generation = new Generation(
            new AssistantMessage(content),
            generationMetadata
        );
        ChatResponseMetadata.Builder metadata = ChatResponseMetadata.builder()
            .model(response.model() == null ? model : response.model());
        if (response.usage() != null) {
            metadata.usage(new DefaultUsage(
                tokenCount(response.usage().promptTokens()),
                tokenCount(response.usage().completionTokens()),
                tokenCount(response.usage().totalTokens())
            ));
        }
        return new ChatResponse(List.of(generation), metadata.build());
    }

    private ChatResponse deltaResponse(String content) {
        return new ChatResponse(
            List.of(new Generation(new AssistantMessage(content))),
            ChatResponseMetadata.builder().model(model).build()
        );
    }

    private ChatResponse completionResponse(io.aither.sdk.chat.ChatResponse response) {
        ChatResponse completed = toSpringResponse(response);
        Generation generation = completed.getResult();
        return new ChatResponse(
            List.of(new Generation(
                new AssistantMessage(""),
                generation.getMetadata()
            )),
            completed.getMetadata()
        );
    }

    private static List<ChatMessage> toAitherMessages(List<Message> springMessages) {
        List<ChatMessage> messages = new ArrayList<>();
        for (Message message : springMessages) {
            if (message instanceof SystemMessage system) {
                messages.add(ChatMessage.system(textOnly(system)));
            } else if (message instanceof UserMessage user) {
                messages.add(ChatMessage.user(textOnly(user)));
            } else if (message instanceof AssistantMessage assistant) {
                messages.add(ChatMessage.assistant(textOnly(assistant)));
            } else if (message instanceof ToolResponseMessage toolResponse) {
                messages.addAll(toAitherToolResponses(toolResponse));
            } else {
                throw new UnsupportedOperationException(
                    "Aither chat does not support message type "
                        + message.getMessageType()
                );
            }
        }
        return List.copyOf(messages);
    }

    private static List<ChatMessage> toAitherToolResponses(
        ToolResponseMessage toolResponse
    ) {
        List<ToolResultPart> results = toolResponse.getResults();
        if (results.isEmpty()) {
            throw new UnsupportedOperationException(
                "Aither chat requires at least one tool response"
            );
        }
        List<ChatMessage> messages = new ArrayList<>(results.size());
        for (ToolResultPart result : results) {
            if (result.isError()) {
                throw new UnsupportedOperationException(
                    "Aither chat does not support tool error messages"
                );
            }
            StringBuilder content = new StringBuilder();
            for (MessagePart part : result.content()) {
                if (!(part instanceof TextPart textPart)) {
                    throw new UnsupportedOperationException(
                        "Aither chat does not support non-text tool responses"
                    );
                }
                content.append(textPart.text());
            }
            messages.add(ChatMessage.tool(content.toString()));
        }
        return messages;
    }

    private static String textOnly(AbstractMessage message) {
        for (MessagePart part : message.getParts()) {
            if (!(part instanceof TextPart)) {
                throw new UnsupportedOperationException(
                    "Aither chat supports text messages only; media and tool calls are unsupported"
                );
            }
        }
        String text = message.getText();
        if (text == null) {
            throw new IllegalArgumentException("Chat message text must not be null");
        }
        return text;
    }

    private static Integer tokenCount(Long value) {
        return value == null ? null : Math.toIntExact(value);
    }

    private static AitherRuntime requireStarted(AitherRuntime runtime) {
        Objects.requireNonNull(runtime, "runtime");
        if (!runtime.isStarted() || runtime.isClosed()) {
            throw new AitherException(
                AitherErrorCode.RUNTIME_NOT_STARTED, "AitherChatModel requires a started Runtime");
        }
        return runtime;
    }
}
