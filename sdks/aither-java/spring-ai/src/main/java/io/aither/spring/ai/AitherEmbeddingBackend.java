package io.aither.spring.ai;

import io.aither.sdk.embedding.Embedding;
import java.util.List;

@FunctionalInterface
interface AitherEmbeddingBackend {
    List<Embedding> embedMany(List<String> inputs);
}
