package app.togata.next;

import android.net.ConnectivityManager;
import android.net.IpPrefix;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.RouteInfo;
import android.net.ProxyInfo;
import android.os.Handler;
import android.os.Looper;
import java.io.IOException;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.Proxy;
import java.net.ProxySelector;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.SocketAddress;
import java.net.URI;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.concurrent.FutureTask;
import java.util.concurrent.TimeUnit;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.RuntimeEnvironment;
import org.robolectric.annotation.Config;
import org.robolectric.shadow.api.Shadow;
import org.robolectric.shadows.ShadowConnectivityManager;
import org.robolectric.shadows.ShadowNetwork;
import org.robolectric.shadows.ShadowNetworkCapabilities;
import static org.robolectric.Shadows.shadowOf;
import static org.junit.Assert.*;

/**
 * 标题：Android 片源网络回归
 * 功能：模拟 VPN 切换、IPv6 路由与分流排除。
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

    @Test public void routerLookupFollowsTheActiveLanOnly() throws Exception {
        MobileDns dns = new MobileDns(RuntimeEnvironment.getApplication());
        ConnectivityManager manager = RuntimeEnvironment.getApplication().getSystemService(ConnectivityManager.class);
        ShadowConnectivityManager connectivity = Shadow.extract(manager);
        Network active = manager.getActiveNetwork();
        NetworkCapabilities caps = new NetworkCapabilities();
        ShadowNetworkCapabilities transports = Shadow.extract(caps);
        transports.addTransportType(NetworkCapabilities.TRANSPORT_WIFI);
        connectivity.setNetworkCapabilities(active, caps);
        LinkProperties link = new LinkProperties();
        IpPrefix prefix = new IpPrefix(InetAddress.getByName("0.0.0.0"), 0);
        link.addRoute(Shadow.newInstance(RouteInfo.class,
                new Class<?>[]{IpPrefix.class, InetAddress.class, String.class},
                new Object[]{prefix, InetAddress.getByName("192.168.12.1"), null}));
        connectivity.setLinkProperties(active, link);
        assertEquals("192.168.12.1", dns.defaultGateway());
        transports.addTransportType(NetworkCapabilities.TRANSPORT_VPN);
        connectivity.setNetworkCapabilities(active, caps);
        assertEquals("", dns.defaultGateway());
        transports.removeTransportType(NetworkCapabilities.TRANSPORT_VPN);
        transports.addTransportType(NetworkCapabilities.TRANSPORT_CELLULAR);
        connectivity.setNetworkCapabilities(active, caps);
        assertEquals("", dns.defaultGateway());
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

        byte[] fake = InetAddress.getByName("198.18.0.42").getAddress();
        byte[] v6 = InetAddress.getByName("2001:2::7").getAddress();
        assertFalse(dns.vpnRoutes(fake));
        transports.addTransportType(NetworkCapabilities.TRANSPORT_VPN);
        connectivity.setNetworkCapabilities(active, caps);
        assertTrue(dns.vpnRoutes(fake));
        for (String other : Arrays.asList("127.0.0.1", "10.1.1.1", "198.17.1.1", "198.20.0.1",
                "8.8.8.8", "::1", "2001:2:1::42")) {
            assertFalse(dns.vpnRoutes(InetAddress.getByName(other).getAddress()));
        }
        assertFalse(dns.vpnRoutes(new byte[0]));
        assertFalse(dns.vpnRoutes(v6));
        assertFalse(dns.vpnRoutes(InetAddress.getByName("198.19.0.7").getAddress()));
        link.addRoute(route("2001:2::", 48, RouteInfo.RTN_UNICAST));
        connectivity.setLinkProperties(active, link);
        assertTrue(dns.vpnRoutes(v6));
        transports.removeTransportType(NetworkCapabilities.TRANSPORT_VPN);
        connectivity.setNetworkCapabilities(active, caps);
        assertFalse(dns.vpnRoutes(fake));
    }

    private static void flush() {
        shadowOf(Looper.getMainLooper()).idleFor(250, TimeUnit.MILLISECONDS);
    }

    @Test public void defaultNetworkBurstAndLossInvalidateOnceAndIgnoreStaleEvents() {
        List<Boolean> seen = new ArrayList<>();
        Network first = ShadowNetwork.newInstance(11);
        MobileDns.Changes changes = new MobileDns.Changes(new Handler(Looper.getMainLooper()), first, seen::add);
        Network second = ShadowNetwork.newInstance(12);
        LinkProperties link = new LinkProperties();
        NetworkCapabilities caps = new NetworkCapabilities();
        ShadowNetworkCapabilities shadow = Shadow.extract(caps);
        shadow.addTransportType(NetworkCapabilities.TRANSPORT_WIFI);
        changes.onAvailable(first);
        changes.onLinkPropertiesChanged(first, link);
        changes.onCapabilitiesChanged(first, caps);
        assertTrue(seen.isEmpty());
        flush();
        assertEquals(Arrays.asList(false), seen);
        shadow.setLinkDownstreamBandwidthKbps(5000);
        changes.onCapabilitiesChanged(first, caps);
        changes.onLinkPropertiesChanged(first, new LinkProperties());
        changes.onAvailable(first);
        flush();
        assertEquals(Arrays.asList(false), seen);
        shadow.addTransportType(NetworkCapabilities.TRANSPORT_VPN);
        changes.onCapabilitiesChanged(first, caps);
        assertEquals(Arrays.asList(false, true), seen);
        changes.onCapabilitiesChanged(first, caps);
        flush();
        assertEquals(Arrays.asList(false, true), seen);
        link.setHttpProxy(ProxyInfo.buildDirectProxy("127.0.0.1", 8888));
        changes.onLinkPropertiesChanged(first, link);
        changes.onLinkPropertiesChanged(first, link);
        flush();
        assertEquals(Arrays.asList(false, true, false), seen);
        changes.onAvailable(second);
        flush();
        changes.onLost(first);
        changes.onCapabilitiesChanged(first, caps);
        changes.onLinkPropertiesChanged(first, link);
        flush();
        assertEquals(Arrays.asList(false, true, false, true), seen);
        changes.onLost(second);
        changes.onLost(second);
        flush();
        assertEquals(Arrays.asList(false, true, false, true, true), seen);
        changes.onAvailable(first);
        changes.close();
        changes.onAvailable(second);
        flush();
        assertEquals(6, seen.size());
    }

    @Test public void dnsAndRouteEditsOnSameNetworkRefreshThePool() throws Exception {
        List<Boolean> seen = new ArrayList<>();
        Network net = ShadowNetwork.newInstance(23);
        MobileDns.Changes changes = new MobileDns.Changes(new Handler(Looper.getMainLooper()), net, seen::add);
        LinkProperties link = new LinkProperties();
        changes.onAvailable(net);
        changes.onLinkPropertiesChanged(net, link);
        flush();
        link.setDnsServers(Arrays.asList(InetAddress.getByName("192.0.2.10")));
        changes.onLinkPropertiesChanged(net, link);
        flush();
        link.addRoute(route("198.18.0.0", 15, RouteInfo.RTN_UNICAST));
        changes.onLinkPropertiesChanged(net, link);
        flush();
        changes.onLost(net);
        changes.onAvailable(ShadowNetwork.newInstance(25));
        flush();
        assertEquals(Arrays.asList(false, false, true, true, true), seen);
        changes.close();
    }

    private static ProxySelector choose(Proxy... proxies) {
        return new ProxySelector() {
            @Override public List<Proxy> select(URI uri) {
                assertEquals("https://catalog.example", uri.toString());
                return Arrays.asList(proxies);
            }
            @Override public void connectFailed(URI uri, SocketAddress endpoint, IOException error) {
                fail("No connection should be attempted");
            }
        };
    }

    @Test public void directHttpSelectionAndVpnRoutesAreIndependent() throws Exception {
        MobileDns dns = new MobileDns(RuntimeEnvironment.getApplication());
        ConnectivityManager manager = RuntimeEnvironment.getApplication().getSystemService(ConnectivityManager.class);
        ShadowConnectivityManager connectivity = Shadow.extract(manager);
        Network active = manager.getActiveNetwork();
        NetworkCapabilities caps = new NetworkCapabilities();
        ShadowNetworkCapabilities transports = Shadow.extract(caps);
        transports.addTransportType(NetworkCapabilities.TRANSPORT_VPN);
        LinkProperties link = new LinkProperties();
        link.addRoute(route("0.0.0.0", 0, RouteInfo.RTN_UNICAST));
        link.addRoute(route("::", 0, RouteInfo.RTN_UNICAST));
        connectivity.setLinkProperties(active, link);
        connectivity.setNetworkCapabilities(active, caps);
        byte[] synthetic = InetAddress.getByName("198.18.0.50").getAddress();
        assertEquals("DIRECT", MobileDns.systemProxy("https://catalog.example", choose(Proxy.NO_PROXY)));
        assertTrue(dns.vpnRoutes(synthetic));
        assertFalse(dns.vpnRoutes(InetAddress.getByName("fdfe:dcba:9876::9").getAddress()));
        link.addRoute(route("198.18.0.0", 24, RouteInfo.RTN_THROW));
        connectivity.setLinkProperties(active, link);
        assertFalse(dns.vpnRoutes(synthetic));
        transports.removeTransportType(NetworkCapabilities.TRANSPORT_VPN);
        connectivity.setNetworkCapabilities(active, caps);
        assertFalse(dns.vpnRoutes(InetAddress.getByName("198.18.1.50").getAddress()));
    }

    @Test public void trackerTransportAcceptsOnlyFixedOriginsAndLoopbackProxy() throws Exception {
        for (String host : Arrays.asList("t1.hloli.org", "tracker.nekomi.cn", "tracker.aburaya.live")) {
            assertTrue(MobileDns.trackerTarget(URI.create("https://" + host + "/announce?test")));
        }
        for (String url : Arrays.asList("https://t1.hloli.org.evil/announce?test",
                "http://t1.hloli.org/announce?test", "https://user@t1.hloli.org/announce?test",
                "https://t1.hloli.org/announce?test#bad", "https://t1.hloli.org:443/announce?test",
                "https://t1.hloli.org/other?test")) {
            assertFalse(MobileDns.trackerTarget(URI.create(url)));
        }
        assertEquals(Proxy.Type.HTTP, MobileDns.trackerProxy("http://127.37.9.42:7890").type());
        assertEquals(Proxy.Type.HTTP, MobileDns.trackerProxy("http://[::1]:7890").type());
        assertEquals(MobileDns.trackerProxy("http://[::1]:7890"),
            MobileDns.trackerProxy("http://[0:0:0:0:0:0:0:1]:7890"));
        for (String proxy : Arrays.asList("http://10.0.0.1:7890", "http://localhost:7890",
                "http://127.0.0.1:0", "http://user@127.0.0.1:7890", "http://127.0.0.1:7890/x")) {
            try {
                MobileDns.trackerProxy(proxy);
                fail("Invalid proxy accepted");
            } catch (IOException expected) {}
        }
    }

    @Test public void changingRouteInterruptsAPendingTrackerConnectOnTheLocalProxy() throws Exception {
        MobileDns dns = new MobileDns(RuntimeEnvironment.getApplication());
        ProxySelector previous = ProxySelector.getDefault();
        try (ServerSocket local = new ServerSocket(0, 1, InetAddress.getByName("127.0.0.1"))) {
            local.setSoTimeout(3000);
            ProxySelector.setDefault(ProxySelector.of((InetSocketAddress) local.getLocalSocketAddress()));
            String proxy = "http://127.0.0.1:" + local.getLocalPort();
            FutureTask<byte[]> pending = new FutureTask<>(() ->
                dns.trackerRequest("https://t1.hloli.org/announce?test", proxy));
            new Thread(pending).start();
            // The local proxy accepts CONNECT but never opens an outbound connection.
            try (Socket tunnel = local.accept()) {
                tunnel.setSoTimeout(3000);
                assertEquals('C', tunnel.getInputStream().read());
                MobileDns.cancelTrackerRequests();
                assertArrayEquals(new byte[]{7}, pending.get(2, TimeUnit.SECONDS));
            }
        } finally {
            ProxySelector.setDefault(previous);
        }
    }

    @Test public void respectsFirstSystemChoiceAndRejectsMalformedProxyDetails() {
        String origin = "https://catalog.example";
        Proxy proxy = new Proxy(Proxy.Type.HTTP, InetSocketAddress.createUnresolved("127.0.0.1", 8888));
        assertEquals("http://127.0.0.1:8888", MobileDns.systemProxy(origin, choose(proxy, Proxy.NO_PROXY)));
        assertEquals("DIRECT", MobileDns.systemProxy(origin, choose(Proxy.NO_PROXY, proxy)));
        assertEquals("http://[::1]:8787", MobileDns.systemProxy(origin, choose(new Proxy(Proxy.Type.HTTP,
                InetSocketAddress.createUnresolved("::1", 8787)))));
        assertEquals("", MobileDns.systemProxy(origin, choose()));
        assertEquals("", MobileDns.systemProxy(origin, null));
        assertEquals("", MobileDns.systemProxy(origin, choose(new Proxy(Proxy.Type.SOCKS,
                InetSocketAddress.createUnresolved("127.0.0.1", 8899)), Proxy.NO_PROXY)));
        assertEquals("", MobileDns.systemProxy(origin, choose(new Proxy(Proxy.Type.HTTP,
                InetSocketAddress.createUnresolved("bad@127.0.0.1", 8899)))));
        for (String invalid : Arrays.asList(origin + "/path", origin + "?query", origin + "#fragment",
                origin + ":8080", "https://user@catalog.example", "file:///local")) {
            assertEquals("", MobileDns.systemProxy(invalid, choose(proxy)));
        }
    }
}
