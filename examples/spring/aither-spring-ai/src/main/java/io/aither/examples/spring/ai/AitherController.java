package io.aither.examples.spring.ai;

import java.util.Map;
import org.springframework.ai.chat.model.ChatModel;
import org.springframework.ai.chat.prompt.Prompt;
import org.springframework.ai.embedding.EmbeddingModel;
import org.springframework.http.MediaType;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RestController;
import reactor.core.publisher.Flux;

@RestController
public class AitherController {
    private final ChatModel chatModel;
    private final EmbeddingModel embeddingModel;

    public AitherController(ChatModel chatModel, EmbeddingModel embeddingModel) {
        this.chatModel = chatModel;
        this.embeddingModel = embeddingModel;
    }

    @PostMapping(value = "/chat", consumes = MediaType.TEXT_PLAIN_VALUE,
        produces = MediaType.TEXT_EVENT_STREAM_VALUE)
    public Flux<String> chat(@RequestBody String message) {
        return chatModel.stream(new Prompt(message))
            .map(response -> response.getResult().getOutput().getText())
            .filter(text -> !text.isEmpty());
    }

    @PostMapping(value = "/embedding", consumes = MediaType.TEXT_PLAIN_VALUE)
    public Map<String, Object> embedding(@RequestBody String text) {
        float[] vector = embeddingModel.embed(text);
        return Map.of("dimensions", vector.length);
    }
}
