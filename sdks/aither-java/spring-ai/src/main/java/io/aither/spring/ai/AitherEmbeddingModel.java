package io.aither.spring.ai;

import io.aither.sdk.client.AitherClient;
import io.aither.sdk.error.AitherErrorCode;
import io.aither.sdk.error.AitherException;
import java.util.ArrayList;
import java.util.List;
import java.util.Objects;
import java.util.concurrent.atomic.AtomicInteger;
import org.springframework.ai.chat.metadata.EmptyUsage;
import org.springframework.ai.embedding.Embedding;
import org.springframework.ai.embedding.EmbeddingModel;
import org.springframework.ai.embedding.EmbeddingOptions;
import org.springframework.ai.embedding.EmbeddingRequest;
import org.springframework.ai.embedding.EmbeddingResponse;
import org.springframework.ai.embedding.EmbeddingResponseMetadata;

/** Spring AI embedding adapter backed by the context's {@link AitherClient}. */
public final class AitherEmbeddingModel implements EmbeddingModel {
    private static final int MAX_BATCH_SIZE = 64;

    private final AitherEmbeddingBackend backend;
    private final String model;
    private final AtomicInteger dimensions;

    /**
     * Creates an embedding model using the configured AitherClient.
     *
     * @param client the context's selected service client
     * @param model configured embedding model name
     * @param dimensions configured vector dimension, or {@code null} when unknown
     */
    public AitherEmbeddingModel(AitherClient client, String model, Integer dimensions) {
        this(new ClientEmbeddingBackend(client), model, dimensions);
    }

    AitherEmbeddingModel(AitherEmbeddingBackend backend, String model, Integer dimensions) {
        this.backend = Objects.requireNonNull(backend, "backend");
        if (model == null || model.isBlank()) {
            throw new IllegalArgumentException("Aither embedding model must be configured");
        }
        if (dimensions != null && dimensions <= 0) {
            throw new IllegalArgumentException("embedding dimensions must be positive");
        }
        this.model = model;
        this.dimensions = new AtomicInteger(dimensions == null ? 0 : dimensions);
    }

    /**
     * Returns the configured Aither model and known vector dimensions.
     *
     * @return immutable model options
     */
    public AitherEmbeddingOptions getOptions() {
        int knownDimensions = dimensions.get();
        return new AitherEmbeddingOptions(
            model,
            knownDimensions == 0 ? null : knownDimensions
        );
    }

    @Override
    public EmbeddingResponse call(EmbeddingRequest request) {
        Objects.requireNonNull(request, "request");
        List<String> requestInputs = Objects.requireNonNull(
            request.getInstructions(),
            "request instructions"
        );
        List<String> inputs = new ArrayList<>(requestInputs);
        validateInputs(inputs);
        validateOptions(request.getOptions());
        List<Embedding> results = new ArrayList<>(inputs.size());
        for (int start = 0; start < inputs.size(); start += MAX_BATCH_SIZE) {
            List<String> batch = inputs.subList(
                start,
                Math.min(start + MAX_BATCH_SIZE, inputs.size())
            );
            List<io.aither.sdk.embedding.Embedding> batchResults;
            try {
                batchResults = Objects.requireNonNull(
                    backend.embedMany(batch),
                    "Aither backend returned no embeddings"
                );
            } catch (RuntimeException failure) {
                throw AitherModelErrors.map(failure);
            }
            if (batchResults.size() != batch.size()) {
                throw new AitherException(
                    AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                    "Aither returned an embedding count that does not match the request"
                );
            }
            for (io.aither.sdk.embedding.Embedding embedding : batchResults) {
                results.add(toSpringEmbedding(embedding, results.size()));
            }
        }
        validateRequestedDimensions(request.getOptions(), results);
        EmbeddingResponseMetadata metadata =
            new EmbeddingResponseMetadata(model, new EmptyUsage());
        return new EmbeddingResponse(List.copyOf(results), metadata);
    }

    @Override
    public float[] embed(org.springframework.ai.document.Document document) {
        Objects.requireNonNull(document, "document");
        String text = document.getText();
        if (text == null || text.isBlank()) {
            throw new IllegalArgumentException("Document text must not be blank");
        }
        return embed(text);
    }

    @Override
    public int dimensions() {
        int knownDimensions = dimensions.get();
        if (knownDimensions != 0) {
            return knownDimensions;
        }
        synchronized (dimensions) {
            knownDimensions = dimensions.get();
            if (knownDimensions == 0) {
                knownDimensions = embed("Test String").length;
                dimensions.set(knownDimensions);
            }
        }
        return knownDimensions;
    }

    private void validateOptions(EmbeddingOptions options) {
        if (options == null) {
            return;
        }
        if (options.getModel() != null && !model.equals(options.getModel())) {
            throw new IllegalArgumentException(
                "Aither request options cannot change the configured embedding model"
            );
        }
        Integer requestedDimensions = options.getDimensions();
        int knownDimensions = dimensions.get();
        if (requestedDimensions != null
            && knownDimensions != 0
            && requestedDimensions != knownDimensions) {
            throw new IllegalArgumentException(
                "Requested dimensions do not match the configured Aither embedding model"
            );
        }
    }

    private static void validateInputs(List<String> inputs) {
        for (String input : inputs) {
            if (input == null || input.isBlank()) {
                throw new IllegalArgumentException("Embedding inputs must not be blank");
            }
        }
    }

    private org.springframework.ai.embedding.Embedding toSpringEmbedding(
        io.aither.sdk.embedding.Embedding embedding,
        int index
    ) {
        Objects.requireNonNull(embedding, "embedding");
        List<Double> values = embedding.vector();
        if (values.isEmpty()) {
            throw new AitherException(
                AitherErrorCode.INVALID_RUNTIME_RESPONSE, "Aither returned an empty embedding vector");
        }
        int expectedDimensions = dimensions.get();
        if (expectedDimensions == 0) {
            dimensions.compareAndSet(0, values.size());
            expectedDimensions = dimensions.get();
        }
        if (values.size() != expectedDimensions) {
            throw new AitherException(AitherErrorCode.INVALID_RUNTIME_RESPONSE, 
                "Aither returned an embedding with inconsistent dimensions"
            );
        }
        float[] vector = new float[values.size()];
        for (int i = 0; i < values.size(); i++) {
            vector[i] = values.get(i).floatValue();
        }
        return new org.springframework.ai.embedding.Embedding(vector, index);
    }

    private static void validateRequestedDimensions(
        EmbeddingOptions options,
        List<org.springframework.ai.embedding.Embedding> results
    ) {
        if (options == null || options.getDimensions() == null) {
            return;
        }
        for (Embedding result : results) {
            if (result.getOutput().length != options.getDimensions()) {
                throw new IllegalArgumentException(
                    "Requested dimensions do not match the returned Aither embedding"
                );
            }
        }
    }
}
