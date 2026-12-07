package io.aither.spring.ai;

import io.aither.sdk.client.AitherClient;
import io.aither.sdk.embedding.Embedding;
import java.util.List;
import java.util.Objects;

final class ClientEmbeddingBackend implements AitherEmbeddingBackend {
    private final AitherClient client;

    public ClientEmbeddingBackend(AitherClient client) {
        this.client = Objects.requireNonNull(client, "client");
    }

    @Override
    public List<Embedding> embedMany(List<String> inputs) {
        return client.embedMany(inputs);
    }
}
