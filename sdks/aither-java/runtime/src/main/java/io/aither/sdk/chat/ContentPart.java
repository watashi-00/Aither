package io.aither.sdk.chat;

import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Objects;
import org.jspecify.annotations.Nullable;

/**
 * One provider-neutral typed content part in a chat message.
 *
 * <p>Plain string content remains the text-only form. A message whose
 * content is a {@code List<ContentPart>} carries media or reasoning:
 * image and audio parts are user-only, reasoning parts assistant-only.
 * Inline {@code data} is base64, at most 5 MiB decoded per part.
 * Reasoning {@code providerState} is opaque state issued by
 * {@code provider} and replays only to that provider; unsupported parts
 * fail with a structured {@code unsupported_content} error instead of
 * being dropped.</p>
 *
 * @param type part kind
 * @param text visible text, or reasoning text for reasoning parts
 * @param mediaType media type for inline image or audio data
 * @param data base64 inline media data
 * @param url https image URL
 * @param provider issuing provider for reasoning parts
 * @param providerState opaque provider state for reasoning parts
 */
public record ContentPart(
    Type type,
    @Nullable String text,
    @Nullable String mediaType,
    @Nullable String data,
    @Nullable String url,
    @Nullable String provider,
    @Nullable Map<String, Object> providerState
) {
    public ContentPart {
        Objects.requireNonNull(type, "type");
        if (providerState != null) {
            providerState = Map.copyOf(providerState);
        }
    }

    /** Kind of a typed content part. */
    public enum Type {
        /** Visible text. */
        TEXT("text"),
        /** Image data or URL. */
        IMAGE("image"),
        /** Audio data. */
        AUDIO("audio"),
        /** Reasoning text, never user-visible. */
        REASONING("reasoning");

        private final String wireName;

        Type(String wireName) {
            this.wireName = wireName;
        }

        /** Returns the Runtime wire name, for example {@code text}. */
        public String wireName() {
            return wireName;
        }

        /** Resolves a Runtime wire name such as {@code text}. */
        public static Type fromWireName(String wireName) {
            for (Type value : values()) {
                if (value.wireName.equals(wireName)) {
                    return value;
                }
            }
            throw new IllegalArgumentException(
                "Unsupported content part type: " + wireName);
        }
    }

    /** Creates a text part. */
    public static ContentPart text(String text) {
        return new ContentPart(
            Type.TEXT, Objects.requireNonNull(text, "text"),
            null, null, null, null, null);
    }

    /** Creates an inline base64 image part. */
    public static ContentPart imageData(String mediaType, String data) {
        return new ContentPart(
            Type.IMAGE, null,
            Objects.requireNonNull(mediaType, "mediaType"),
            Objects.requireNonNull(data, "data"),
            null, null, null);
    }

    /** Creates an https image URL part. */
    public static ContentPart imageUrl(String url) {
        return new ContentPart(
            Type.IMAGE, null, null, null,
            Objects.requireNonNull(url, "url"), null, null);
    }

    /**
     * Creates an inline base64 audio part. Supported media types are
     * {@code audio/wav}, {@code audio/x-wav}, {@code audio/mpeg}, and
     * {@code audio/mp3}; other formats fail Runtime validation with
     * {@code invalid_content}.
     */
    public static ContentPart audioData(String mediaType, String data) {
        return new ContentPart(
            Type.AUDIO, null,
            Objects.requireNonNull(mediaType, "mediaType"),
            Objects.requireNonNull(data, "data"),
            null, null, null);
    }

    /** Creates a reasoning part, optionally with provider state. */
    public static ContentPart reasoning(
            String text, String provider, Map<String, Object> providerState) {
        return new ContentPart(
            Type.REASONING, text, null, null, null, provider, providerState);
    }

    /** Converts this part to its Runtime wire map. */
    public Map<String, Object> toMap() {
        Map<String, Object> map = new LinkedHashMap<>();
        map.put("type", type.wireName());
        if (text != null) {
            map.put("text", text);
        }
        if (mediaType != null) {
            map.put("media_type", mediaType);
        }
        if (data != null) {
            map.put("data", data);
        }
        if (url != null) {
            map.put("url", url);
        }
        if (provider != null) {
            map.put("provider", provider);
        }
        if (providerState != null) {
            map.put("provider_state", providerState);
        }
        return Map.copyOf(map);
    }

    /** Parses a Runtime wire map into a typed part. */
    public static ContentPart fromMap(Map<?, ?> map) {
        Objects.requireNonNull(map, "map");
        Map<String, Object> state = null;
        if (map.get("provider_state") instanceof Map<?, ?> rawState) {
            state = new LinkedHashMap<>();
            for (Map.Entry<?, ?> entry : rawState.entrySet()) {
                if (entry.getKey() instanceof String key) {
                    state.put(key, entry.getValue());
                }
            }
        }
        return new ContentPart(
            Type.fromWireName(stringOrNull(map.get("type"))),
            stringOrNull(map.get("text")),
            stringOrNull(map.get("media_type")),
            stringOrNull(map.get("data")),
            stringOrNull(map.get("url")),
            stringOrNull(map.get("provider")),
            state);
    }

    private static String stringOrNull(Object value) {
        return value instanceof String text ? text : null;
    }
}
