package io.aither.sdk.internal.processing;

import java.io.ByteArrayOutputStream;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.util.LinkedHashMap;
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
 *
 * <p>Literal semantics mirror Lua 5.5, the Runtime the loader
 * evaluates the same files with: short string escapes (bell,
 * backspace, form feed, newline, carriage return, tab, vertical
 * tab, hex, decimal, unicode and whitespace-skipping), long
 * bracket strings and comments with levels, decimal and
 * hexadecimal integer and float numerals, table constructors where a
 * later field overwrites an earlier one and a {@code nil} field
 * removes its key. A literal the parser cannot represent exactly as
 * the loader would read it (for example a string that is not valid
 * UTF-8, which a Java string cannot carry) is rejected explicitly
 * instead of being read as a different value.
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
        // Lua loadfile skips a byte order mark and a first line
        // starting with '#'; the loader reads the same file that way.
        String text = source;
        if (text.startsWith("\uFEFF")) {
            text = text.substring(1);
        }
        if (text.startsWith("#")) {
            int newline = text.indexOf('\n');
            text = newline < 0 ? "" : text.substring(newline + 1);
        }
        LuaLiteral parser = new LuaLiteral(text, origin);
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
        if (current == '"' || current == '\'' || longBracketLevel(index) >= 0) {
            String text = parseStringLiteral();
            skipSpace();
            while (source.startsWith("..", index)
                && !source.startsWith("...", index)) {
                index += 2;
                skipSpace();
                if (index < source.length()
                    && (source.charAt(index) == '"'
                        || source.charAt(index) == '\''
                        || longBracketLevel(index) >= 0)) {
                    text += parseStringLiteral();
                } else {
                    throw failure(
                        "only literal strings can be concatenated"
                            + " in a declaration read at build time");
                }
                skipSpace();
            }
            return text;
        }
        if (Character.isDigit(current)
            || (current == '.' && index + 1 < source.length()
                && Character.isDigit(source.charAt(index + 1)))
            || current == '-') {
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
        int positional = 0;
        while (true) {
            skipSpace();
            if (index < source.length() && source.charAt(index) == '}') {
                index++;
                break;
            }
            int saved = index;
            String key = null;
            boolean keyed = false;
            if (index < source.length()
                && (isNameStart(source.charAt(index)))) {
                String name = parseName();
                skipSpace();
                if (index < source.length() && source.charAt(index) == '='
                    && !source.startsWith("==", index)) {
                    index++;
                    key = name;
                    keyed = true;
                } else {
                    index = saved;
                }
            } else if (index < source.length()
                && source.charAt(index) == '['
                && longBracketLevel(index) < 0) {
                index++;
                Object keyValue = parseValue();
                skipSpace();
                expect(']');
                skipSpace();
                expect('=');
                key = tableKey(keyValue);
                keyed = true;
            }
            Object value = parseValue();
            if (!keyed) {
                positional++;
                key = String.valueOf(positional);
            }
            // Lua table constructors assign in order: a later field
            // overwrites an earlier one, and assigning nil removes
            // the key. A positional nil leaves a hole at its index.
            if (value == null) {
                table.remove(key);
            } else {
                table.put(key, value);
            }
            skipSpace();
            if (index < source.length()
                && (source.charAt(index) == ','
                    || source.charAt(index) == ';')) {
                index++;
            } else if (index < source.length()
                && source.charAt(index) != '}') {
                throw failure("expected ',' or '}' in table constructor");
            }
        }
        return table;
    }

    /**
     * The map key for a literal table key. String keys stay as they
     * are and integer keys (including integral floats, which Lua
     * treats as the same key) become their decimal form, matching
     * how positional fields are keyed. Any other key cannot name a
     * manifest or declaration field; it is encoded so validation
     * rejects it where a field name is required instead of the
     * parser inventing a name for it.
     */
    private String tableKey(Object keyValue) {
        if (keyValue instanceof String text) {
            return text;
        }
        if (keyValue instanceof Number number) {
            double value = number.doubleValue();
            if (value == Math.rint(value)
                && value >= Long.MIN_VALUE && value <= Long.MAX_VALUE) {
                return String.valueOf((long) value);
            }
            return "\u0000number:" + value;
        }
        if (keyValue == null) {
            throw failure("table key cannot be nil");
        }
        if (keyValue instanceof Boolean flag) {
            return "\u0000boolean:" + flag;
        }
        throw failure(
            "a table cannot be a key in a declaration read at build time");
    }

    private String parseStringLiteral() {
        if (longBracketLevel(index) >= 0) {
            return parseLongString();
        }
        return parseShortString();
    }

    /** Level of a long bracket opening at position, or -1. */
    private int longBracketLevel(int position) {
        if (position >= source.length() || source.charAt(position) != '[') {
            return -1;
        }
        int cursor = position + 1;
        while (cursor < source.length() && source.charAt(cursor) == '=') {
            cursor++;
        }
        if (cursor < source.length() && source.charAt(cursor) == '[') {
            return cursor - position - 1;
        }
        return -1;
    }

    private String parseLongString() {
        int level = longBracketLevel(index);
        index += level + 2;
        // A newline immediately after the opening bracket is skipped.
        if (index < source.length()
            && (source.charAt(index) == '\n' || source.charAt(index) == '\r')) {
            skipNewline();
        }
        String close = "]" + "=".repeat(level) + "]";
        int end = source.indexOf(close, index);
        if (end < 0) {
            throw failure("unterminated long string");
        }
        String text = source.substring(index, end);
        index = end + close.length();
        return text;
    }

    private void skipNewline() {
        char first = source.charAt(index++);
        if (index < source.length()
            && (source.charAt(index) == '\n' || source.charAt(index) == '\r')
            && source.charAt(index) != first) {
            index++;
        }
    }

    /**
     * A short string, decoded the way Lua decodes it: escapes
     * produce bytes, and the resulting byte string must be valid
     * UTF-8 to be the same string in Java. A byte string that is
     * not valid UTF-8 is rejected naming the divergence instead of
     * being silently read as different characters.
     */
    private String parseShortString() {
        char quote = source.charAt(index++);
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        while (index < source.length()) {
            char current = source.charAt(index++);
            if (current == quote) {
                return decodeUtf8(bytes.toByteArray());
            }
            if (current == '\n' || current == '\r') {
                throw failure("unfinished string");
            }
            if (current != '\\') {
                writeUtf8(bytes, current);
                continue;
            }
            if (index >= source.length()) {
                break;
            }
            char escaped = source.charAt(index++);
            switch (escaped) {
                case 'a' -> bytes.write(7);
                case 'b' -> bytes.write(8);
                case 'f' -> bytes.write(12);
                case 'n' -> bytes.write('\n');
                case 'r' -> bytes.write('\r');
                case 't' -> bytes.write('\t');
                case 'v' -> bytes.write(11);
                case '\\' -> bytes.write('\\');
                case '"' -> bytes.write('"');
                case '\'' -> bytes.write('\'');
                case '\n', '\r' -> {
                    index--;
                    skipNewline();
                    bytes.write('\n');
                }
                case 'x' -> bytes.write(hexEscape());
                case 'u' -> unicodeEscape(bytes);
                case 'z' -> skipSpaceAndNewlines();
                default -> {
                    if (escaped >= '0' && escaped <= '9') {
                        bytes.write(decimalEscape(escaped));
                    } else {
                        throw failure(
                            "invalid escape sequence '\\" + escaped + "'");
                    }
                }
            }
        }
        throw failure("unterminated string");
    }

    private int hexEscape() {
        if (index + 2 > source.length()
            || !isHex(source.charAt(index))
            || !isHex(source.charAt(index + 1))) {
            throw failure("hexadecimal digit expected in '\\x' escape");
        }
        int value = Integer.parseInt(source.substring(index, index + 2), 16);
        index += 2;
        return value;
    }

    private int decimalEscape(char first) {
        int value = first - '0';
        for (int digits = 1; digits < 3 && index < source.length(); digits++) {
            char current = source.charAt(index);
            if (current < '0' || current > '9') {
                break;
            }
            value = value * 10 + (current - '0');
            index++;
        }
        if (value > 255) {
            throw failure("decimal escape too large");
        }
        return value;
    }

    private void unicodeEscape(ByteArrayOutputStream bytes) {
        if (index >= source.length() || source.charAt(index) != '{') {
            throw failure("missing '{' in '\\u' escape");
        }
        index++;
        int start = index;
        while (index < source.length() && isHex(source.charAt(index))) {
            index++;
        }
        if (start == index || index >= source.length()
            || source.charAt(index) != '}') {
            throw failure("missing '}' in '\\u' escape");
        }
        long codePoint;
        try {
            codePoint = Long.parseLong(source.substring(start, index), 16);
        } catch (NumberFormatException tooLarge) {
            throw failure("UTF-8 value too large in '\\u' escape");
        }
        index++;
        if (codePoint > 0x10FFFF
            || (codePoint >= 0xD800 && codePoint <= 0xDFFF)) {
            throw failure(
                "'\\u' escape names a code point a Java string cannot"
                    + " carry; use the character itself in the"
                    + " declaration");
        }
        byte[] encoded = new String(Character.toChars((int) codePoint))
            .getBytes(StandardCharsets.UTF_8);
        bytes.write(encoded, 0, encoded.length);
    }

    private void skipSpaceAndNewlines() {
        while (index < source.length()
            && Character.isWhitespace(source.charAt(index))) {
            index++;
        }
    }

    private void writeUtf8(ByteArrayOutputStream bytes, char current) {
        if (Character.isHighSurrogate(current)
            && index < source.length()
            && Character.isLowSurrogate(source.charAt(index))) {
            char low = source.charAt(index++);
            byte[] encoded = new String(new char[] { current, low })
                .getBytes(StandardCharsets.UTF_8);
            bytes.write(encoded, 0, encoded.length);
            return;
        }
        byte[] encoded = String.valueOf(current)
            .getBytes(StandardCharsets.UTF_8);
        bytes.write(encoded, 0, encoded.length);
    }

    private String decodeUtf8(byte[] bytes) {
        try {
            return StandardCharsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(ByteBuffer.wrap(bytes))
                .toString();
        } catch (CharacterCodingException invalid) {
            throw failure(
                "string is not valid UTF-8; a declaration read at build"
                    + " time cannot carry Lua byte strings that are not"
                    + " UTF-8 text");
        }
    }

    /**
     * A Lua numeral: decimal or hexadecimal, integer or float, with
     * an optional unary minus. Integer literals that fit the signed
     * 64-bit range stay exact; a decimal integer past that range is
     * a float in Lua and a hexadecimal integer wraps, both mirrored
     * here. A malformed numeral is rejected as Lua rejects it,
     * including a name character or underscore glued to the digits.
     */
    private Number parseNumber() {
        boolean negative = false;
        while (source.charAt(index) == '-') {
            negative = !negative;
            index++;
            skipSpace();
            if (index >= source.length()
                || !(Character.isDigit(source.charAt(index))
                    || (source.charAt(index) == '.'
                        && index + 1 < source.length()
                        && Character.isDigit(source.charAt(index + 1))))) {
                throw failure(
                    "only a literal number can follow '-' in a"
                        + " declaration read at build time");
            }
        }
        int start = index;
        Number value;
        if (source.startsWith("0x", index)
            || source.startsWith("0X", index)) {
            value = parseHexNumber(start);
        } else {
            value = parseDecimalNumber(start);
        }
        if (index < source.length()) {
            char next = source.charAt(index);
            if (isNameStart(next) || Character.isDigit(next) || next == '_') {
                throw failure(
                    "malformed number near '"
                        + source.substring(start, index + 1) + "'");
            }
            if (next == '.' && index + 1 < source.length()
                && Character.isDigit(source.charAt(index + 1))) {
                throw failure(
                    "malformed number near '"
                        + source.substring(start, index + 2) + "'");
            }
        }
        if (!negative) {
            return value;
        }
        if (value instanceof Long integral) {
            return -integral;
        }
        return -value.doubleValue();
    }

    private Number parseDecimalNumber(int start) {
        boolean floating = false;
        while (index < source.length()
            && Character.isDigit(source.charAt(index))) {
            index++;
        }
        if (index < source.length() && source.charAt(index) == '.'
            && !source.startsWith("..", index)) {
            floating = true;
            index++;
            while (index < source.length()
                && Character.isDigit(source.charAt(index))) {
                index++;
            }
        }
        if (index < source.length()
            && (source.charAt(index) == 'e' || source.charAt(index) == 'E')) {
            floating = true;
            index++;
            if (index < source.length()
                && (source.charAt(index) == '+'
                    || source.charAt(index) == '-')) {
                index++;
            }
            if (index >= source.length()
                || !Character.isDigit(source.charAt(index))) {
                throw failure(
                    "malformed number near '"
                        + source.substring(start, index) + "'");
            }
            while (index < source.length()
                && Character.isDigit(source.charAt(index))) {
                index++;
            }
        }
        String text = source.substring(start, index);
        if (!floating) {
            try {
                return Long.parseLong(text);
            } catch (NumberFormatException overflow) {
                // A decimal integer past the signed 64-bit range is
                // read as a float by Lua.
                return Double.parseDouble(text);
            }
        }
        return Double.parseDouble(text);
    }

    private Number parseHexNumber(int start) {
        index += 2;
        int digitsStart = index;
        while (index < source.length() && isHex(source.charAt(index))) {
            index++;
        }
        boolean floating = false;
        if (index < source.length() && source.charAt(index) == '.'
            && !source.startsWith("..", index)) {
            floating = true;
            index++;
            while (index < source.length() && isHex(source.charAt(index))) {
                index++;
            }
        }
        if (index == digitsStart
            || (floating && index == digitsStart + 1)) {
            throw failure(
                "malformed number near '"
                    + source.substring(start, index) + "'");
        }
        if (index < source.length()
            && (source.charAt(index) == 'p' || source.charAt(index) == 'P')) {
            floating = true;
            index++;
            if (index < source.length()
                && (source.charAt(index) == '+'
                    || source.charAt(index) == '-')) {
                index++;
            }
            if (index >= source.length()
                || !Character.isDigit(source.charAt(index))) {
                throw failure(
                    "malformed number near '"
                        + source.substring(start, index) + "'");
            }
            while (index < source.length()
                && Character.isDigit(source.charAt(index))) {
                index++;
            }
        }
        String text = source.substring(start, index);
        if (!floating) {
            // Hexadecimal integers wrap modulo 2^64 in Lua.
            long wrapped = 0;
            for (char digit : text.substring(2).toCharArray()) {
                wrapped = wrapped * 16 + Character.digit(digit, 16);
            }
            return wrapped;
        }
        return hexFloat(text);
    }

    /** Value of a hexadecimal float literal, with or without p exponent. */
    private double hexFloat(String text) {
        String body = text.substring(2);
        int exponent = 0;
        int p = Math.max(body.indexOf('p'), body.indexOf('P'));
        if (p >= 0) {
            exponent = Integer.parseInt(body.substring(p + 1));
            body = body.substring(0, p);
        }
        int dot = body.indexOf('.');
        String digits = dot < 0
            ? body
            : body.substring(0, dot) + body.substring(dot + 1);
        int fractionDigits = dot < 0 ? 0 : body.length() - dot - 1;
        double value = 0;
        for (char digit : digits.toCharArray()) {
            value = value * 16 + Character.digit(digit, 16);
        }
        return Math.scalb(value, exponent - fractionDigits * 4);
    }

    private static boolean isHex(char current) {
        return Character.digit(current, 16) >= 0;
    }

    private static boolean isNameStart(char current) {
        return Character.isLetter(current) || current == '_';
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
            } else if (source.startsWith("--", index)) {
                int level = longBracketLevel(index + 2);
                if (level >= 0) {
                    String close = "]" + "=".repeat(level) + "]";
                    int end = source.indexOf(close, index + 2 + level + 2);
                    if (end < 0) {
                        throw failure("unterminated long comment");
                    }
                    index = end + close.length();
                } else {
                    int end = source.indexOf('\n', index);
                    index = end < 0 ? source.length() : end + 1;
                }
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
