package io.aither.spring.ai;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;

import io.aither.sdk.embedding.Embedding;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.atomic.AtomicInteger;
import org.junit.jupiter.api.Test;
import org.springframework.ai.embedding.EmbeddingRequest;
import org.springframework.ai.retry.NonTransientAiException;

final class AitherEmbeddingModelTest {
    @Test
    void splitsBatchesAndPreservesEmbeddingOrder() {
        List<List<String>> batches = new ArrayList<>();
        AitherEmbeddingModel model = new AitherEmbeddingModel(inputs -> {
            batches.add(List.copyOf(inputs));
            return inputs.stream()
                .map(input -> new Embedding(
                    "embedding-model",
                    List.of((double) Integer.parseInt(input.substring(6)), 0.5)
                ))
                .toList();
        }, "embedding-model", null);
        List<String> inputs = new ArrayList<>();
        for (int i = 0; i < 65; i++) {
            inputs.add("input-" + i);
        }

        var response = model.call(new EmbeddingRequest(inputs, null));

        assertEquals(List.of(64, 1), batches.stream().map(List::size).toList());
        assertEquals(65, response.getResults().size());
        assertEquals(64, response.getResults().get(64).getIndex());
        assertEquals(64.0f, response.getResults().get(64).getOutput()[0]);
        assertEquals(2, model.dimensions());
    }

    @Test
    void rejectsBlankInputAndModelOverrideBeforeCallingBackend() {
        AtomicInteger calls = new AtomicInteger();
        AitherEmbeddingModel model = new AitherEmbeddingModel(inputs -> {
            calls.incrementAndGet();
            return List.of();
        }, "configured-model", null);

        assertThrows(IllegalArgumentException.class, () ->
            model.call(new EmbeddingRequest(List.of(" "), null))
        );
        assertThrows(IllegalArgumentException.class, () ->
            model.call(new EmbeddingRequest(
                List.of("text"),
                AitherEmbeddingOptions.builder().model("other-model").build()
            ))
        );
        assertEquals(0, calls.get());
    }

    @Test
    void cachesDimensionsOnFirstExplicitRequest() {
        AtomicInteger calls = new AtomicInteger();
        AitherEmbeddingModel model = new AitherEmbeddingModel(inputs -> {
            calls.incrementAndGet();
            return inputs.stream()
                .map(input -> new Embedding("model", List.of(1.0, 2.0, 3.0)))
                .toList();
        }, "model", null);

        assertEquals(3, model.dimensions());
        assertEquals(3, model.dimensions());
        assertEquals(1, calls.get());
    }

    @Test
    void mapsBackendFailuresToNonTransientAiExceptions() {
        AitherEmbeddingModel model = new AitherEmbeddingModel(inputs -> {
            throw new IllegalStateException("provider failed");
        }, "model", null);

        assertThrows(NonTransientAiException.class, () ->
            model.call(new EmbeddingRequest(List.of("text"), null))
        );
    }
}
