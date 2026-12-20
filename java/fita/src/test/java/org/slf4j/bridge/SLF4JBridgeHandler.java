package org.slf4j.bridge;

import java.util.logging.Handler;
import java.util.logging.LogRecord;

/** A stand-in for the jul-to-slf4j bridge, by name only: the SDK knows the class by its name, without depending on it. */
public class SLF4JBridgeHandler extends Handler {
    @Override
    public void publish(LogRecord record) {}

    @Override
    public void flush() {}

    @Override
    public void close() {}
}
