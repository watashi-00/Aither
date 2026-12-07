package io.aither.spring.ai;

import org.springframework.ai.embedding.EmbeddingOptions;

/**
 * Supported per-request options for the configured Aither embedding model.
 *
 * @param model requested model, which must match the configured Aither model
 * @param dimensions requested vector dimensions, when known
 */
public record AitherEmbeddingOptions(String model, Integer dimensions)
    implements EmbeddingOptions {
    /** Validates the requested model and dimensions. */
    public AitherEmbeddingOptions {
        if (model != null && model.isBlank()) {
            throw new IllegalArgumentException("model must not be blank");
        }
        if (dimensions != null && dimensions <= 0) {
            throw new IllegalArgumentException("dimensions must be positive");
        }
    }

    /**
     * Creates a builder for Aither embedding options.
     *
     * @return the options builder
     */
    public static Builder builder() {
        return new Builder();
    }

    @Override
    public String getModel() {
        return model;
    }

    @Override
    public Integer getDimensions() {
        return dimensions;
    }

    /** Builder for {@link AitherEmbeddingOptions}. */
    public static final class Builder {
        private String model;
        private Integer dimensions;

        private Builder() {}

        /**
         * Sets the configured model name.
         *
         * @param value model name
         * @return this builder
         */
        public Builder model(String value) {
            model = value;
            return this;
        }

        /**
         * Sets the requested vector dimensions.
         *
         * @param value dimensions, or {@code null} when unspecified
         * @return this builder
         */
        public Builder dimensions(Integer value) {
            dimensions = value;
            return this;
        }

        /**
         * Builds the options.
         *
         * @return validated embedding options
         */
        public AitherEmbeddingOptions build() {
            return new AitherEmbeddingOptions(model, dimensions);
        }
    }
}
