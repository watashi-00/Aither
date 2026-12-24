package io.aither.sdk.internal.processing;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Reads a Lua file that returns one literal table: the manifest and
 * typed function declaration of an extension.
 *
 * <p>Build-time generation must not execute extension code in the
 * compiler or the IDE, so this parser accepts only literal tables,
 * strings (including concatenation of literals), numbers and
 * booleans. Anything computed is rejected naming the file and
 * position; an extension that computes its declaration uses the
 * Maven plugin path, which reads the normalized declaration document
 * through the Runtime instead.
 */
final class LuaLiteral {

    private final String source;
    private final String origin;
    private int index;

    private LuaLiteral(String source, String origin) {
        this.source = source;
        this.origin = origin;
    }

    static Map<String, Object> parseTable(String source, String origin) {
        LuaLiteral parser = new LuaLiteral(source, origin);
        parser.skipSpace();
        parser.expectKeyword("return");
        Object value = parser.parseValue();
        parser.skipSpace();
        if (parser.index != parser.source.length()) {
            throw parser.failure("unexpected content after the returned table");
        }
        if (!(value instanceof Map<?, ?>)) {
            throw parser.failure("the file must return a table");
        }
        @SuppressWarnings("unchecked")
        Map<String, Object> table = (Map<String, Object>) value;
        return table;
    }

    private Object parseValue() {
        skipSpace();
        if (index >= source.length()) {
            throw failure("unexpected end of file");
        }
        char current = source.charAt(index);
        if (current == '{') {
            return parseTableValue();
        }
        if (current == '"' || current == '\'') {
            String text = parseString();
            skipSpace();
            while (source.startsWith("..", index)) {
                index += 2;
                skipSpace();
                if (index < source.length()
                    && (source.charAt(index) == '"'
                        || source.charAt(index) == '\'')) {
                    text += parseString();
                } else {
                    throw failure(
                        "only literal strings can be concatenated"
                            + " in a declaration read at build time");
                }
                skipSpace();
            }
            return text;
        }
        if (source.startsWith("[[", index)) {
            int end = source.indexOf("]]", index + 2);
            if (end < 0) {
                throw failure("unterminated long string");
            }
            String text = source.substring(index + 2, end);
            index = end + 2;
            return text;
        }
        if (Character.isDigit(current)
            || (current == '-' && index + 1 < source.length()
                && Character.isDigit(source.charAt(index + 1)))) {
            return parseNumber();
        }
        String word = parseName();
        return switch (word) {
            case "true" -> Boolean.TRUE;
            case "false" -> Boolean.FALSE;
            case "nil" -> null;
            default -> throw failure(
                "'" + word + "' is not a literal; a declaration read"
                    + " at build time cannot compute values");
        };
    }

    private Map<String, Object> parseTableValue() {
        expect('{');
        Map<String, Object> table = new LinkedHashMap<>();
        List<Object> positional = new ArrayList<>();
        while (true) {
            skipSpace();
            if (index < source.length() && source.charAt(index) == '}') {
                index++;
                break;
            }
            int saved = index;
            String key = null;
            if (index < source.length()
                && (Character.isLetter(source.charAt(index))
                    || source.charAt(index) == '_')) {
                String name = parseName();
                skipSpace();
                if (index < source.length() && source.charAt(index) == '='
                    && !source.startsWith("==", index)) {
                    index++;
                    key = name;
                } else {
                    index = saved;
                }
            } else if (index < source.length()
                && source.charAt(index) == '['
                && !source.startsWith("[[", index)) {
                index++;
                Object keyValue = parseValue();
                skipSpace();
                expect(']');
                skipSpace();
                expect('=');
                key = String.valueOf(keyValue);
            }
            Object value = parseValue();
            if (key == null) {
                positional.add(value);
            } else if (value != null) {
                table.put(key, value);
            }
            skipSpace();
            if (index < source.length()
                && (source.charAt(index) == ','
                    || source.charAt(index) == ';')) {
                index++;
            }
        }
        for (int position = 0; position < positional.size(); position++) {
            table.put(String.valueOf(position + 1), positional.get(position));
        }
        return table;
    }

    private String parseString() {
        char quote = source.charAt(index++);
        StringBuilder text = new StringBuilder();
        while (index < source.length()) {
            char current = source.charAt(index++);
            if (current == quote) {
                return text.toString();
            }
            if (current == '\\' && index < source.length()) {
                char escaped = source.charAt(index++);
                text.append(switch (escaped) {
                    case 'n' -> '\n';
                    case 't' -> '\t';
                    case 'r' -> '\r';
                    default -> escaped;
                });
            } else {
                text.append(current);
            }
        }
        throw failure("unterminated string");
    }

    private Double parseNumber() {
        int start = index;
        if (source.charAt(index) == '-') {
            index++;
        }
        while (index < source.length()
            && "0123456789.eE+-xXabcdefABCDEF"
                .indexOf(source.charAt(index)) >= 0) {
            char current = source.charAt(index);
            index++;
            if ((current == 'e' || current == 'E')
                && index < source.length()
                && (source.charAt(index) == '+'
                    || source.charAt(index) == '-')) {
                index++;
            }
        }
        String text = source.substring(start, index);
        try {
            return Double.parseDouble(text);
        } catch (NumberFormatException failure) {
            throw failure("invalid number '" + text + "'");
        }
    }

    private String parseName() {
        skipSpace();
        int start = index;
        while (index < source.length()
            && (Character.isLetterOrDigit(source.charAt(index))
                || source.charAt(index) == '_')) {
            index++;
        }
        if (start == index) {
            throw failure("expected a literal value");
        }
        return source.substring(start, index);
    }

    private void expectKeyword(String keyword) {
        String word = parseName();
        if (!word.equals(keyword)) {
            throw failure("the file must return a literal table");
        }
    }

    private void expect(char expected) {
        skipSpace();
        if (index >= source.length() || source.charAt(index) != expected) {
            throw failure("expected '" + expected + "'");
        }
        index++;
    }

    private void skipSpace() {
        while (index < source.length()) {
            char current = source.charAt(index);
            if (Character.isWhitespace(current)) {
                index++;
            } else if (source.startsWith("--[[", index)) {
                int end = source.indexOf("]]", index + 4);
                index = end < 0 ? source.length() : end + 2;
            } else if (source.startsWith("--", index)) {
                int end = source.indexOf('\n', index);
                index = end < 0 ? source.length() : end + 1;
            } else {
                return;
            }
        }
    }

    private IllegalArgumentException failure(String message) {
        int line = 1;
        for (int position = 0; position < Math.min(index, source.length());
            position++) {
            if (source.charAt(position) == '\n') {
                line++;
            }
        }
        return new IllegalArgumentException(
            origin + ":" + line + ": " + message);
    }
}
