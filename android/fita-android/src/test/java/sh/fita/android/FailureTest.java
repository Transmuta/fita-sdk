package sh.fita.android;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;

import android.content.pm.PackageManager;
import java.io.EOFException;
import java.io.File;
import java.io.IOException;
import java.io.InterruptedIOException;
import java.net.ConnectException;
import java.net.NetworkInterface;
import java.net.SocketException;
import java.net.SocketTimeoutException;
import java.net.UnknownHostException;
import java.security.cert.CertificateException;
import java.util.Collections;
import javax.net.ssl.SSLHandshakeException;
import javax.net.ssl.SSLPeerUnverifiedException;
import org.junit.jupiter.api.Test;

/** Why a request had no answer, by the errors Android and OkHttp throw. */
class FailureTest {
    final Fakes.FakePlatform phone = new Fakes.FakePlatform(new File("."));

    String kind(Throwable error) {
        return Failure.of(error, new Device(phone));
    }

    static Throwable because(Throwable error, Throwable cause) {
        return error.initCause(cause);
    }

    @Test
    void eachErrorHasItsKind() {
        assertEquals("dns", kind(new UnknownHostException("Unable to resolve host \"api.example.com\"")));
        assertEquals("tls", kind(because(new SSLHandshakeException("x"), new CertificateException("Trust anchor for certification path not found."))));
        assertEquals("tls", kind(new SSLPeerUnverifiedException("Hostname api.example.com not verified")));
        assertEquals("tls", kind(new SSLHandshakeException("protocol version")));
        assertEquals("timeout", kind(new SocketTimeoutException("failed to connect")));
        assertEquals("timeout", kind(because(new SSLHandshakeException("x"), new SocketTimeoutException("Read timed out"))));
        assertEquals("timeout", kind(new InterruptedIOException("timeout")));
        assertEquals("abort", kind(new InterruptedIOException("interrupted")));
    }

    @Test
    void whatCannotBeToldIsTheNetwork() {
        assertEquals("network", kind(new ConnectException("connect failed: ECONNREFUSED (Connection refused)")));
        // a connection that fell in the middle of the handshake refused no certificate
        assertEquals("network", kind(because(new SSLHandshakeException("connection closed"), new EOFException())));
        assertEquals("network", kind(because(new SSLHandshakeException("x"), new SocketException("Connection reset"))));
        assertEquals("network", kind(new IOException("unexpected end of stream")));
        assertEquals("network", kind(null));
        Throwable a = new IOException("a");
        because(a, new IOException("b", a));
        assertEquals("network", kind(a), "a cause that goes around in circles");
    }

    @Test
    void withoutANetworkANameThatWasNotFoundAndNoRouteAreOffline() {
        Throwable noRoute = because(new ConnectException("Failed to connect"), new ConnectException("connect failed: ENETUNREACH (Network is unreachable)"));
        assertEquals("network", kind(noRoute), "an IPv6 address, on a network without it");
        phone.offline = true;
        assertEquals("offline", kind(noRoute));
        assertEquals("offline", kind(new UnknownHostException("api.example.com")));
        assertEquals("timeout", kind(new SocketTimeoutException()), "only when the error asks for it");
        // a device that can't tell
        Device broken = new Device(new Fakes.FakePlatform(null) {
            @Override
            public boolean isOffline() {
                throw new SecurityException("ACCESS_NETWORK_STATE");
            }
        });
        assertEquals("dns", Failure.of(new UnknownHostException("x"), broken));
    }

    @Test
    void withoutThePermissionTheInterfacesAnswer() throws Exception {
        boolean[] granted = {false};
        AndroidPlatform real = new AndroidPlatform(new AppTest.FakeApp(new File(".")) {
            @Override
            public int checkCallingOrSelfPermission(String permission) {
                return granted[0] ? PackageManager.PERMISSION_GRANTED : PackageManager.PERMISSION_DENIED;
            }
        });
        boolean any = false;
        for (NetworkInterface each : Collections.list(NetworkInterface.getNetworkInterfaces())) any |= AndroidPlatform.reaches(each);
        assertEquals(!any, real.isOffline());
        granted[0] = true;
        assertFalse(real.isOffline(), "Android did not say: it is not told as offline");
    }

    @Test
    void theLoopbackReachesNowhere() throws Exception {
        for (NetworkInterface each : Collections.list(NetworkInterface.getNetworkInterfaces())) {
            if (each.isLoopback()) assertFalse(AndroidPlatform.reaches(each));
        }
    }
}
