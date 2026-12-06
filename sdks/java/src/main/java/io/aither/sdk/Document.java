package io.aither.sdk;

import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Objects;

/**
 * A document indexed by the Runtime's configured VectorStore.
 *
 * @param id stable document identifier
 * @param text non-empty document content
 * @param metadata optional immutable metadata
 */
public record Document(String id, String text, Map<String, Object> metadata) {
    public Document {
        if (id == null || id.isBlank()) {
            throw new IllegalArgumentException("Document id must not be blank");
        }
        if (text == null || text.isBlank()) {
            throw new IllegalArgumentException("Document text must not be blank");
        }
        if (metadata != null) {
            metadata = Map.copyOf(metadata);
        }
    }

    /** Creates a document without metadata. */
    public Document(String id, String text) {
        this(id, text, null);
    }

    /** Returns a builder for a document. */
    public static Builder builder() {
        return new Builder();
    }

    Map<String, Object> toMap() {
        Map<String, Object> value = new LinkedHashMap<>();
        value.put("id", id);
        value.put("text", text);
        if (metadata != null) {
            value.put("metadata", metadata);
        }
        return value;
    }

    public static final class Builder {
        private String id;
        private String text;
        private final Map<String, Object> metadata = new LinkedHashMap<>();

        private Builder() {}

        /** Sets the stable document identifier. */
        public Builder id(String id) {
            this.id = id;
            return this;
        }

        /** Sets the non-empty document content. */
        public Builder text(String text) {
            this.text = text;
            return this;
        }

        /** Adds one metadata entry. */
        public Builder metadata(String key, Object value) {
            if (key == null || key.isBlank()) {
                throw new IllegalArgumentException("Metadata key must not be blank");
            }
            metadata.put(key, Objects.requireNonNull(value, "value"));
            return this;
        }

        /** Adds metadata entries from a map. */
        public Builder metadata(Map<String, ?> values) {
            Objects.requireNonNull(values, "metadata");
            for (Map.Entry<String, ?> entry : values.entrySet()) {
                metadata(entry.getKey(), entry.getValue());
            }
            return this;
        }

        /** Validates and builds the document. */
        public Document build() {
            return new Document(id, text, metadata.isEmpty() ? null : metadata);
        }
    }
}
