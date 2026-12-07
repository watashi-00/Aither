package io.aither.spring.ai;

import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Objects;
import org.springframework.boot.context.properties.ConfigurationProperties;

/** Per-request options for the Aither Spring AI models. */
@ConfigurationProperties(prefix = "spring.ai.aither")
public class AitherSpringAiProperties {
    private Model chat = new Model();
    private Model embedding = new Model();

    /** Creates empty Aither-specific Spring AI options. */
    public AitherSpringAiProperties() {}

    /**
     * Returns Aither chat request options.
     *
     * @return chat options
     */
    public Model getChat() {
        return chat;
    }

    /**
     * Sets Aither chat request options.
     *
     * @param chat chat options
     */
    public void setChat(Model chat) {
        this.chat = Objects.requireNonNull(chat, "chat");
    }

    /**
     * Returns Aither embedding request options.
     *
     * @return embedding options
     */
    public Model getEmbedding() {
        return embedding;
    }

    /**
     * Sets Aither embedding request options.
     *
     * @param embedding embedding options
     */
    public void setEmbedding(Model embedding) {
        this.embedding = Objects.requireNonNull(embedding, "embedding");
    }

    /** Options supported by one Spring AI model adapter. */
    public static class Model {
        private Map<String, Object> options = new LinkedHashMap<>();

        /** Creates an empty option map. */
        public Model() {}

        /**
         * Returns additional per-request options.
         *
         * @return model options
         */
        public Map<String, Object> getOptions() {
            return options;
        }

        /**
         * Sets additional per-request options.
         *
         * @param options model options
         */
        public void setOptions(Map<String, Object> options) {
            this.options = Objects.requireNonNull(options, "options");
        }
    }
}
