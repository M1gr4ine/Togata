package app.togata.next;

import android.content.Context;
import android.net.ConnectivityManager;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.RouteInfo;
import android.os.Build;
import android.os.Handler;
import java.io.IOException;
import java.io.InputStream;
import java.net.SocketTimeoutException;
import javax.net.ssl.HttpsURLConnection;
import javax.net.ssl.SSLException;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.Proxy;
import java.net.ProxySelector;
import java.net.URI;
import java.net.UnknownHostException;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashSet;
import java.util.List;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.ScheduledThreadPoolExecutor;
import java.util.concurrent.TimeUnit;
import java.util.function.Consumer;

/**
 * 标题：Android 片源地址校验
 * 功能：为片库和 Rust 中继检查当前应用的 VPN 路由。
 * 作者：Togata contributors
 * 创建日期：2026-12-25 09:38:38
 */
final class MobileDns {
    private final ConnectivityManager networks;

    MobileDns(Context context) {
        networks = context.getApplicationContext().getSystemService(ConnectivityManager.class);
    }

    // Called by the optional mapping service. Never inspect an underlying
    // network to find a router when the app's default route uses a VPN.
    String defaultGateway() {
        Network active = networks.getActiveNetwork();
        if (active == null) return "";
        NetworkCapabilities caps = networks.getNetworkCapabilities(active);
        if (caps == null || caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
                || caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)
                || !(caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)
                    || caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET))) return "";
        LinkProperties link = networks.getLinkProperties(active);
        if (link == null) return "";
        InetAddress gateway = null;
        for (RouteInfo route : link.getRoutes()) {
            if (!route.isDefaultRoute() || !(route.getDestination().getAddress() instanceof Inet4Address)) continue;
            InetAddress next = route.getGateway();
            if (!(next instanceof Inet4Address) || !next.isSiteLocalAddress()
                    || (gateway != null && !next.equals(gateway))) return "";
            gateway = next;
        }
        return gateway != null && active.equals(networks.getActiveNetwork()) ? gateway.getHostAddress() : "";
    }

    boolean vpnRoutes(byte[] address) throws UnknownHostException {
        if (address == null) return false;
        boolean synthetic = address.length == 4 && (address[0] & 255) == 198 &&
                (address[1] == 18 || address[1] == 19)
            || address.length == 16 && address[0] == 0x20 && address[1] == 1 &&
                address[2] == 0 && address[3] == 2 && address[4] == 0 && address[5] == 0;
        return synthetic && vpnRoutes(InetAddress.getByAddress(address));
    }

    // Only the calling app's default VPN can own a synthetic DNS answer.
    // A more specific exclusion wins over a full-tunnel default route.
    private boolean vpnRoutes(InetAddress address) {
        Network active = networks.getActiveNetwork();
        if (active == null) return false;
        NetworkCapabilities caps = networks.getNetworkCapabilities(active);
        if (caps == null || !caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) return false;
        LinkProperties link = networks.getLinkProperties(active);
        if (link == null) return false;
        int longest = -1;
        boolean allowed = false;
        for (RouteInfo route : link.getRoutes()) {
            if (!route.matches(address)) continue;
            int length = route.getDestination().getPrefixLength();
            if (length < longest) continue;
            boolean unicast = Build.VERSION.SDK_INT < 33 || route.getType() == RouteInfo.RTN_UNICAST;
            // Reject conflicting equal-length routes regardless of iteration order.
            allowed = unicast && (length > longest || allowed);
            longest = length;
        }
        return allowed && active.equals(networks.getActiveNetwork());
    }

    // Invoked from Rust on a worker thread. Only the bare origin is passed
    // to Android's selector, including any system-managed PAC implementation.
    String systemProxy(String origin) {
        return systemProxy(origin, ProxySelector.getDefault());
    }

    static String systemProxy(String origin, ProxySelector selector) {
        if (selector == null) return "";
        try {
            URI url = URI.create(origin);
            if (!("https".equals(url.getScheme()) || "http".equals(url.getScheme()))
                    || url.getHost() == null || url.getPort() != -1 || url.getUserInfo() != null
                    || url.getRawQuery() != null || url.getRawFragment() != null
                    || !"".equals(url.getRawPath())) return "";
            List<Proxy> routes = selector.select(url);
            if (routes == null || routes.isEmpty()) return "";
            Proxy first = routes.get(0);
            if (first == Proxy.NO_PROXY) return "DIRECT";
            if (first.type() != Proxy.Type.HTTP || !(first.address() instanceof InetSocketAddress)) return "";
            InetSocketAddress endpoint = (InetSocketAddress) first.address();
            String host = endpoint.getHostString();
            if (host.isEmpty() || host.length() > 253 || endpoint.getPort() == 0) return "";
            if (host.startsWith("[") && host.endsWith("]")) host = host.substring(1, host.length() - 1);
            if (host.contains(":")) {
                if (!host.matches("[0-9A-Fa-f:.]+")) return "";
                host = "[" + host + "]";
            } else if (!host.matches("[a-zA-Z0-9.-]+")) {
                return "";
            }
            return "http://" + host + ":" + endpoint.getPort();
        } catch (RuntimeException error) {
            return "";
        }
    }

    // Only the three built-in HTTPS origins can receive the binary announce
    // query. Proxy selection sees the origin alone, never this URL.
    static boolean trackerTarget(URI url) {
        String host = url.getHost();
        return "https".equals(url.getScheme()) && url.getRawUserInfo() == null
            && url.getPort() == -1 && url.getRawFragment() == null
            && "/announce".equals(url.getRawPath()) && url.getRawQuery() != null
            && ("t1.hloli.org".equals(host) || "tracker.nekomi.cn".equals(host)
                || "tracker.aburaya.live".equals(host));
    }

    static Proxy trackerProxy(String selected) throws IOException {
        URI uri = URI.create(selected);
        String host = uri.getHost();
        if (!"http".equals(uri.getScheme()) || host == null || uri.getPort() < 1 || uri.getPort() > 65535
                || uri.getRawUserInfo() != null || !"".equals(uri.getRawPath())
                || uri.getRawQuery() != null || uri.getRawFragment() != null
                || !(host.matches("127(\\.[0-9]{1,3}){3}") || host.matches("\\[[0-9a-fA-F:]+\\]"))) {
            throw new IOException("Invalid local proxy");
        }
        InetAddress ip = InetAddress.getByName(host);
        if (!ip.isLoopbackAddress()) throw new IOException("Non-loopback address");
        return new Proxy(Proxy.Type.HTTP, new InetSocketAddress(ip, uri.getPort()));
    }

    private static final ScheduledThreadPoolExecutor deadlines = new ScheduledThreadPoolExecutor(1);
    private static final HashSet<HttpsURLConnection> announces = new HashSet<>();
    private static volatile long routeVersion;
    static {
        deadlines.setRemoveOnCancelPolicy(true);
        deadlines.setKeepAliveTime(10, TimeUnit.SECONDS);
        deadlines.allowCoreThreadTimeOut(true);
    }

    // Rust can drop its future while the Android HTTP stack is still reading.
    // Never block the main network callback on an in-flight socket.
    static void cancelTrackerRequests() {
        synchronized (announces) {
            routeVersion++;
            for (HttpsURLConnection request : announces) deadlines.execute(request::disconnect);
            announces.clear();
        }
    }

    // A valid bencoded dictionary cannot be one byte. Use single-byte status
    // codes for JNI so exception strings and signed URLs never leave this call.
    byte[] trackerRequest(String raw, String selected) {
        long version = routeVersion;
        HttpsURLConnection request = null;
        ScheduledFuture<?> deadline = null;
        try {
            URI url = URI.create(raw);
            if (raw.length() > 4096 || !trackerTarget(url)) return new byte[]{1};
            Proxy proxy = trackerProxy(selected);
            if (!proxy.equals(trackerProxy(systemProxy("https://" + url.getHost())))) return new byte[]{1};
            request = (HttpsURLConnection) url.toURL().openConnection(proxy);
            request.setInstanceFollowRedirects(false);
            request.setUseCaches(false);
            request.setConnectTimeout(3000);
            request.setReadTimeout(3000);
            request.setRequestProperty("Accept-Encoding", "identity");
            request.setRequestProperty("User-Agent", "Togata/3 (https://github.com/M1gr4ine/Togata)");
            synchronized (announces) {
                if (version != routeVersion) return new byte[]{7};
                announces.add(request);
            }
            // A read timeout alone does not stop a trickle of response bytes.
            deadline = deadlines.schedule(request::disconnect, 5, TimeUnit.SECONDS);
            if (request.getResponseCode() != 200) return new byte[]{2};
            String encoding = request.getContentEncoding();
            if (encoding != null && !"identity".equalsIgnoreCase(encoding)) return new byte[]{3};
            int length = request.getContentLength();
            if (length > 16384) return new byte[]{4};
            try (InputStream stream = request.getInputStream()) {
                byte[] body = new byte[16385];
                int size = 0;
                while (size < body.length) {
                    int n = stream.read(body, size, body.length - size);
                    if (n < 0) break;
                    size += n;
                }
                if (size < 2 || size > 16384 || (length >= 0 && length != size)) return new byte[]{4};
                return Arrays.copyOf(body, size);
            }
        } catch (SSLException error) {
            return new byte[]{5};
        } catch (SocketTimeoutException error) {
            return new byte[]{6};
        } catch (IOException | RuntimeException error) {
            return new byte[]{7};
        } finally {
            if (deadline != null) deadline.cancel(false);
            if (request != null) {
                synchronized (announces) {
                    announces.remove(request);
                }
                request.disconnect();
            }
        }
    }

    // All callbacks run on the supplied main handler. Track only the default
    // network. A late onLost(A) must not invalidate the new default B.
    static final class Changes extends ConnectivityManager.NetworkCallback {
        private final Handler handler;
        private final Consumer<Boolean> changed;
        private Network current;
        private List<Object> path, link;
        private int capabilities = -1;
        private boolean closed, pending;
        private final Runnable flush = this::flush;

        Changes(Handler handler, Network initial, Consumer<Boolean> changed) {
            this.handler = handler;
            current = initial;
            this.changed = changed;
        }

        private void notifyChange(boolean routeChanged) {
            // Do not wait for DNS and capability updates before stopping BT.
            if (routeChanged) {
                if (pending) handler.removeCallbacks(flush);
                pending = false;
                changed.accept(true);
                return;
            }
            // Coalesce a bounded burst. Continuous notifications must not
            // postpone a necessary refresh indefinitely.
            if (!pending) {
                pending = true;
                handler.postDelayed(flush, 160);
            }
        }

        private void flush() {
            if (closed) return;
            pending = false;
            changed.accept(false);
        }

        @Override public void onAvailable(Network network) {
            if (closed || network.equals(current)) return;
            current = network;
            path = link = null;
            capabilities = -1;
            notifyChange(true);
        }

        @Override public void onLost(Network network) {
            if (closed || !network.equals(current)) return;
            current = null;
            path = link = null;
            capabilities = -1;
            notifyChange(true);
        }

        @Override public void onLinkPropertiesChanged(Network network, LinkProperties info) {
            if (closed || !network.equals(current)) return;
            List<Object> nextPath = Arrays.asList(info.getInterfaceName(), new HashSet<>(info.getRoutes()),
                new HashSet<>(info.getLinkAddresses()));
            List<Object> next = Arrays.asList(nextPath, info.getDomains(),
                new ArrayList<>(info.getDnsServers()), info.getHttpProxy(), info.getMtu(),
                Build.VERSION.SDK_INT >= 28 && info.isPrivateDnsActive(),
                Build.VERSION.SDK_INT >= 28 ? info.getPrivateDnsServerName() : null,
                Build.VERSION.SDK_INT >= 30 ? info.getNat64Prefix() : null);
            if (!next.equals(link)) {
                boolean routeChanged = path != null && !nextPath.equals(path);
                path = nextPath;
                link = next;
                notifyChange(routeChanged);
            }
        }

        @Override public void onCapabilitiesChanged(Network network, NetworkCapabilities caps) {
            if (closed || !network.equals(current)) return;
            // Ignore signal strength, metering and bandwidth fluctuations.
            int next = (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) ? 1 : 0)
                | (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ? 2 : 0)
                | (caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) ? 4 : 0)
                | (caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) ? 8 : 0)
                | (caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) ? 16 : 0)
                | (caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) ? 32 : 0)
                | (caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_CAPTIVE_PORTAL) ? 64 : 0)
                | (caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) ? 128 : 0)
                | (Build.VERSION.SDK_INT >= 28 &&
                    caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_SUSPENDED) ? 256 : 0);
            if (next != capabilities) {
                // A captive-portal or validation update alone does not change the egress.
                boolean routeChanged = capabilities != -1 && ((next ^ capabilities) & (1 | 2 | 4 | 8 | 128)) != 0;
                capabilities = next;
                notifyChange(routeChanged);
            }
        }

        void close() {
            closed = true;
            handler.removeCallbacks(flush);
            current = null;
            path = link = null;
        }
    }
}
