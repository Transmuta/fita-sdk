package sh.fita.android;

import java.io.EOFException;
import java.io.InterruptedIOException;
import java.net.SocketException;
import java.net.SocketTimeoutException;
import java.net.UnknownHostException;
import java.security.cert.CertificateException;
import javax.net.ssl.SSLException;

/**
 * Why a request had no answer ({@code failures} in {@code contract/device_spans.json}), by the types of Java's network,
 * which OkHttp and {@code HttpURLConnection} throw as they are. What can't be told is {@link #NETWORK}.
 */
final class Failure {
    static final String OFFLINE = "offline";
    static final String DNS = "dns";
    static final String TLS = "tls";
    static final String TIMEOUT = "timeout";
    static final String NETWORK = "network";
    static final String ABORT = "abort";

    private static final int MAX_CAUSES = 10;

    private Failure() {}

    static String of(Throwable error, Device device) {
        if (has(error, UnknownHostException.class)) return device.isOffline() ? OFFLINE : DNS;
        // the certificate, before the handshake that failed because of it
        if (has(error, CertificateException.class)) return TLS;
        // a thread that was interrupted: whoever was waiting gave up
        if (says(error, "interrupted") && !has(error, SocketTimeoutException.class)) return ABORT;
        if (has(error, InterruptedIOException.class)) return TIMEOUT;
        // no route, which Android says in the message: also for an IPv6 address on a network that only has IPv4
        if (has(error, SocketException.class) && says(error, "ENETUNREACH")) return device.isOffline() ? OFFLINE : NETWORK;
        // a connection that fell in the middle of a handshake refused nothing
        if (has(error, SSLException.class)) return has(error, SocketException.class) || has(error, EOFException.class) ? NETWORK : TLS;
        return NETWORK;
    }

    private static boolean has(Throwable error, Class<? extends Throwable> type) {
        int left = MAX_CAUSES;
        for (Throwable e = error; e != null && left-- > 0; e = e.getCause()) if (type.isInstance(e)) return true;
        return false;
    }

    private static boolean says(Throwable error, String word) {
        int left = MAX_CAUSES;
        for (Throwable e = error; e != null && left-- > 0; e = e.getCause()) if (String.valueOf(e.getMessage()).contains(word)) return true;
        return false;
    }
}
