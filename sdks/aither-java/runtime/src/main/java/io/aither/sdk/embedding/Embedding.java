package io.aither.sdk.embedding;

import java.util.List;

/**
 * An embedding vector returned by the configured provider.
 *
 * @param model provider model identifier
 * @param vector immutable embedding values
 */
public record Embedding(String model, List<Double> vector) {
    public Embedding {
        vector = List.copyOf(vector);
    }

    /** Returns the number of values in the vector. */
    public int dimensions() {
        return vector.size();
    }
}
