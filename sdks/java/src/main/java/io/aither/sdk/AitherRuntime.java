package io.aither.sdk;

import java.util.Map;
import java.util.Objects;

public final class AitherRuntime implements AutoCloseable {
    static {
        System.loadLibrary("aither_java");
    }

    public record Config(
        String bootstrapPath,
        String luaPath,
        String luaCPath,
        Map<String, Object> hostConfiguration
    ) {
        public Config {
            Objects.requireNonNull(bootstrapPath, "bootstrapPath");
            Objects.requireNonNull(luaPath, "luaPath");
            Objects.requireNonNull(luaCPath, "luaCPath");
            Objects.requireNonNull(hostConfiguration, "hostConfiguration");
        }
    }

    private long handle;

    private AitherRuntime(long handle) {
        this.handle = handle;
    }

    public static AitherRuntime create(Config config) {
        Objects.requireNonNull(config, "config");
        long handle = nativeCreate(
            config.bootstrapPath(),
            config.luaPath(),
            config.luaCPath(),
            config.hostConfiguration()
        );
        return new AitherRuntime(handle);
    }

    public synchronized Object invoke(String method, Object... arguments) {
        Objects.requireNonNull(method, "method");
        Objects.requireNonNull(arguments, "arguments");
        return nativeInvoke(requireHandle(), method, arguments, true);
    }

    public synchronized void invokeWithoutResult(String method, Object... arguments) {
        Objects.requireNonNull(method, "method");
        Objects.requireNonNull(arguments, "arguments");
        nativeInvoke(requireHandle(), method, arguments, false);
    }

    @Override
    public synchronized void close() {
        if (handle != 0) {
            nativeDestroy(handle);
            handle = 0;
        }
    }

    private long requireHandle() {
        if (handle == 0) {
            throw new IllegalStateException("Runtime has been closed");
        }
        return handle;
    }

    private static native long nativeCreate(
        String bootstrapPath,
        String luaPath,
        String luaCPath,
        Map<String, Object> hostConfiguration
    );

    private static native void nativeDestroy(long handle);

    private static native Object nativeInvoke(
        long handle,
        String method,
        Object[] arguments,
        boolean captureResult
    );
}
