package io.aither.spring.ai;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.math.BigDecimal;
import org.springframework.ai.chat.prompt.ChatOptions;

/** Chat options for Aither, including provider-specific request values. */
public final class AitherChatOptions implements ChatOptions {
    private final String model;
    private final Double frequencyPenalty;
    private final Integer maxTokens;
    private final Double presencePenalty;
    private final List<String> stopSequences;
    private final Double temperature;
    private final Integer topK;
    private final Double topP;
    private final Map<String, Object> providerOptions;

    private AitherChatOptions(Builder builder) {
        model = builder.model;
        frequencyPenalty = builder.frequencyPenalty;
        maxTokens = builder.maxTokens;
        presencePenalty = builder.presencePenalty;
        stopSequences = builder.stopSequences == null
            ? null
            : List.copyOf(builder.stopSequences);
        temperature = builder.temperature;
        topK = builder.topK;
        topP = builder.topP;
        providerOptions = Map.copyOf(builder.providerOptions);
    }

    /**
     * Creates an Aither chat options builder.
     *
     * @return the options builder
     */
    public static Builder builder() {
        return new Builder();
    }

    static AitherChatOptions configured(String model, Map<String, ?> options) {
        Builder builder = builder().model(model).options(options);
        builder.frequencyPenalty(decimalOption(options, "frequency_penalty"));
        builder.maxTokens(integerOption(options, "max_tokens"));
        builder.presencePenalty(decimalOption(options, "presence_penalty"));
        builder.temperature(decimalOption(options, "temperature"));
        builder.topK(integerOption(options, "top_k"));
        builder.topP(decimalOption(options, "top_p"));
        Object stop = options.get("stop");
        if (stop instanceof String stopSequence) {
            builder.stopSequences(List.of(stopSequence));
        } else if (stop instanceof List<?> stopSequences) {
            List<String> values = new ArrayList<>(stopSequences.size());
            for (Object value : stopSequences) {
                if (!(value instanceof String text)) {
                    throw new IllegalArgumentException(
                        "Aither stop sequences must contain only strings"
                    );
                }
                values.add(text);
            }
            builder.stopSequences(values);
        } else if (stop != null) {
            throw new IllegalArgumentException("Aither stop sequences must be text");
        }
        return builder.build();
    }

    @Override
    public String getModel() {
        return model;
    }

    @Override
    public Double getFrequencyPenalty() {
        return frequencyPenalty;
    }

    @Override
    public Integer getMaxTokens() {
        return maxTokens;
    }

    @Override
    public Double getPresencePenalty() {
        return presencePenalty;
    }

    @Override
    public List<String> getStopSequences() {
        return stopSequences;
    }

    @Override
    public Double getTemperature() {
        return temperature;
    }

    @Override
    public Integer getTopK() {
        return topK;
    }

    @Override
    public Double getTopP() {
        return topP;
    }

    /**
     * Returns the immutable provider-specific options.
     *
     * @return provider-specific options
     */
    public Map<String, Object> getProviderOptions() {
        return providerOptions;
    }

    @Override
    public Builder mutate() {
        return new Builder(this);
    }

    Map<String, Object> toRuntimeOptions(String configuredModel) {
        if (model != null && !model.equals(configuredModel)) {
            throw new IllegalArgumentException(
                "Aither request options cannot change the configured chat model"
            );
        }
        Map<String, Object> options = new LinkedHashMap<>(providerOptions);
        Object optionModel = options.remove("model");
        if (optionModel != null && !configuredModel.equals(optionModel)) {
            throw new IllegalArgumentException(
                "Aither request options cannot change the configured chat model"
            );
        }
        put(options, "frequency_penalty", frequencyPenalty);
        put(options, "max_tokens", maxTokens);
        put(options, "presence_penalty", presencePenalty);
        put(options, "stop", stopSequences);
        put(options, "temperature", temperature);
        put(options, "top_k", topK);
        put(options, "top_p", topP);
        return Map.copyOf(options);
    }

    private static void put(Map<String, Object> options, String key, Object value) {
        if (value != null) {
            options.put(key, value);
        }
    }

    private static Double decimalOption(Map<String, ?> options, String key) {
        Object value = options.get(key);
        if (value == null) {
            return null;
        }
        if (!(value instanceof Number)) {
            throw new IllegalArgumentException("Aither option " + key + " must be numeric");
        }
        return ((Number) value).doubleValue();
    }

    private static Integer integerOption(Map<String, ?> options, String key) {
        Object value = options.get(key);
        if (value == null) {
            return null;
        }
        if (!(value instanceof Number)) {
            throw new IllegalArgumentException("Aither option " + key + " must be numeric");
        }
        try {
            return new BigDecimal(value.toString()).intValueExact();
        } catch (NumberFormatException | ArithmeticException invalid) {
            throw new IllegalArgumentException(
                "Aither option " + key + " must be an integer",
                invalid
            );
        }
    }

    /** Builder for {@link AitherChatOptions}. */
    public static final class Builder implements ChatOptions.Builder<Builder> {
        private String model;
        private Double frequencyPenalty;
        private Integer maxTokens;
        private Double presencePenalty;
        private List<String> stopSequences;
        private Double temperature;
        private Integer topK;
        private Double topP;
        private final Map<String, Object> providerOptions = new LinkedHashMap<>();

        private Builder() {}

        private Builder(AitherChatOptions options) {
            model = options.model;
            frequencyPenalty = options.frequencyPenalty;
            maxTokens = options.maxTokens;
            presencePenalty = options.presencePenalty;
            stopSequences = options.stopSequences == null
                ? null
                : new ArrayList<>(options.stopSequences);
            temperature = options.temperature;
            topK = options.topK;
            topP = options.topP;
            providerOptions.putAll(options.providerOptions);
        }

        @Override
        public Builder clone() {
            return new Builder(build());
        }

        @Override
        public Builder model(String value) {
            model = value;
            return this;
        }

        @Override
        public Builder frequencyPenalty(Double value) {
            frequencyPenalty = value;
            return this;
        }

        @Override
        public Builder maxTokens(Integer value) {
            maxTokens = value;
            return this;
        }

        @Override
        public Builder presencePenalty(Double value) {
            presencePenalty = value;
            return this;
        }

        @Override
        public Builder stopSequences(List<String> value) {
            stopSequences = value == null ? null : List.copyOf(value);
            return this;
        }

        @Override
        public Builder temperature(Double value) {
            temperature = value;
            return this;
        }

        @Override
        public Builder topK(Integer value) {
            topK = value;
            return this;
        }

        @Override
        public Builder topP(Double value) {
            topP = value;
            return this;
        }

        /**
         * Replaces all provider-specific request options.
         *
         * @param values provider option values
         * @return this builder
         */
        public Builder options(Map<String, ?> values) {
            providerOptions.clear();
            Objects.requireNonNull(values, "values").forEach(this::option);
            return this;
        }

        /**
         * Sets one provider-specific request option.
         *
         * @param key provider option name
         * @param value option value
         * @return this builder
         */
        public Builder option(String key, Object value) {
            if (key == null || key.isBlank()) {
                throw new IllegalArgumentException("option key must not be blank");
            }
            providerOptions.put(key, Objects.requireNonNull(value, "value"));
            return this;
        }

        @Override
        public Builder combineWith(ChatOptions.Builder<?> other) {
            ChatOptions options = Objects.requireNonNull(other, "other").build();
            if (model == null) {
                model = options.getModel();
            }
            if (frequencyPenalty == null) {
                frequencyPenalty = options.getFrequencyPenalty();
            }
            if (maxTokens == null) {
                maxTokens = options.getMaxTokens();
            }
            if (presencePenalty == null) {
                presencePenalty = options.getPresencePenalty();
            }
            if (stopSequences == null) {
                stopSequences = options.getStopSequences();
            }
            if (temperature == null) {
                temperature = options.getTemperature();
            }
            if (topK == null) {
                topK = options.getTopK();
            }
            if (topP == null) {
                topP = options.getTopP();
            }
            if (options instanceof AitherChatOptions aitherOptions) {
                aitherOptions.providerOptions.forEach(providerOptions::putIfAbsent);
            }
            return this;
        }

        @Override
        public AitherChatOptions build() {
            return new AitherChatOptions(this);
        }
    }
}
