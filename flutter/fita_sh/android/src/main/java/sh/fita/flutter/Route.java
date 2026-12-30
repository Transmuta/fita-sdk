package sh.fita.flutter;

import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import java.io.FileDescriptor;
import java.net.InetAddress;

/**
 * Whether the device has a way out to the internet. A name that was not found is the same error with and without
 * internet, and only the system tells the two apart. It asks for the route to an address, as a UDP socket does when it
 * connects: nothing goes out, and the app needs no other permission.
 */
final class Route {
    // addresses kept for documentation (RFC 5737 and 3849): they belong to nobody, and only the default route takes them
    private static final byte[] V4 = {(byte) 192, 0, 2, 1};
    private static final byte[] V6 = {0x20, 0x01, 0x0d, (byte) 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1};

    private Route() {}

    /** Off the main thread. {@code null} when it cannot tell. */
    static Boolean exists() {
        Boolean v4 = to(V4, OsConstants.AF_INET);
        if (Boolean.TRUE.equals(v4)) return true;
        Boolean v6 = to(V6, OsConstants.AF_INET6);
        if (Boolean.TRUE.equals(v6)) return true;
        return v4 == null || v6 == null ? null : Boolean.FALSE;
    }

    private static Boolean to(byte[] address, int family) {
        FileDescriptor socket = null;
        try {
            socket = Os.socket(family, OsConstants.SOCK_DGRAM, 0);
            Os.connect(socket, InetAddress.getByAddress(address), 53);
            return true;
        } catch (ErrnoException e) {
            boolean none = e.errno == OsConstants.ENETUNREACH
                    || e.errno == OsConstants.ENETDOWN
                    || e.errno == OsConstants.EHOSTUNREACH
                    || e.errno == OsConstants.EADDRNOTAVAIL
                    || e.errno == OsConstants.EAFNOSUPPORT;
            return none ? Boolean.FALSE : null;
        } catch (Exception e) {
            return null;
        } finally {
            try {
                if (socket != null) Os.close(socket);
            } catch (ErrnoException e) {
                // already closed
            }
        }
    }
}
