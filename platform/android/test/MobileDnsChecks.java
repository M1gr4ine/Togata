package app.togata.next;

import android.net.ConnectivityManager;
import android.net.IpPrefix;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.RouteInfo;
import java.net.InetAddress;
import java.net.UnknownHostException;
import java.util.Arrays;
import java.util.Collections;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.RuntimeEnvironment;
import org.robolectric.annotation.Config;
import org.robolectric.shadow.api.Shadow;
import org.robolectric.shadows.ShadowConnectivityManager;
import org.robolectric.shadows.ShadowNetworkCapabilities;
import static org.junit.Assert.*;

/**
 * 标题：Android 片源网络回归
 * 功能：模拟 VPN 切换、分流排除和混合 DNS 应答。
 * 作者：Togata contributors
 * 创建日期：2026-12-25 09:41:16
 */
@RunWith(RobolectricTestRunner.class)
@Config(sdk = 35, manifest = Config.NONE)
public class MobileDnsChecks {
    private static RouteInfo route(String ip, int bits, int type) throws Exception {
        IpPrefix prefix = new IpPrefix(InetAddress.getByName(ip), bits);
        return Shadow.newInstance(RouteInfo.class, new Class<?>[]{IpPrefix.class, int.class},
            new Object[]{prefix, type});
    }

    @Test public void onlyDefaultVpnRoutesMayCarryFakeDnsAnswers() throws Exception {
        MobileDns dns = new MobileDns(RuntimeEnvironment.getApplication());
        ConnectivityManager manager = RuntimeEnvironment.getApplication().getSystemService(ConnectivityManager.class);
        ShadowConnectivityManager connectivity = Shadow.extract(manager);
        Network active = manager.getActiveNetwork();
        NetworkCapabilities caps = new NetworkCapabilities();
        ShadowNetworkCapabilities transports = Shadow.extract(caps);
        transports.addTransportType(NetworkCapabilities.TRANSPORT_WIFI);
        connectivity.setNetworkCapabilities(active, caps);
        LinkProperties link = new LinkProperties();
        link.addRoute(route("0.0.0.0", 0, RouteInfo.RTN_UNICAST));
        link.addRoute(route("198.19.0.0", 16, RouteInfo.RTN_THROW));
        connectivity.setLinkProperties(active, link);

        InetAddress fake = InetAddress.getByName("198.18.0.42");
        InetAddress v6 = InetAddress.getByName("2001:2::7");
        InetAddress real = InetAddress.getByName("8.8.8.8");
        assertFalse(MobileDns.publicIp(fake));
        assertThrows(UnknownHostException.class, () -> dns.select(Collections.singletonList(fake)));
        transports.addTransportType(NetworkCapabilities.TRANSPORT_VPN);
        connectivity.setNetworkCapabilities(active, caps);
        assertEquals(Collections.singletonList(fake), dns.select(Arrays.asList(v6, fake)));
        assertEquals(Collections.singletonList(real), dns.select(Arrays.asList(real, fake)));
        assertFalse(dns.vpnRoutes(InetAddress.getByName("198.19.0.7")));
        for (String blocked : Arrays.asList("127.0.0.1", "10.0.0.1", "169.254.169.254", "::1", "fc00::1")) {
            InetAddress local = InetAddress.getByName(blocked);
            assertThrows(UnknownHostException.class, () -> dns.select(Arrays.asList(fake, local)));
        }
        link.addRoute(route("2001:2::", 48, RouteInfo.RTN_UNICAST));
        connectivity.setLinkProperties(active, link);
        assertEquals(Collections.singletonList(v6), dns.select(Collections.singletonList(v6)));
        transports.removeTransportType(NetworkCapabilities.TRANSPORT_VPN);
        connectivity.setNetworkCapabilities(active, caps);
        assertThrows(UnknownHostException.class, () -> dns.select(Collections.singletonList(fake)));
    }
}
