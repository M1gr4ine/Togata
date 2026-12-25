package app.togata.next;

import android.content.Context;
import android.net.ConnectivityManager;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.RouteInfo;
import android.os.Build;
import java.net.InetAddress;
import java.net.UnknownHostException;
import java.util.ArrayList;
import java.util.List;
import okhttp3.Dns;

/**
 * 标题：Android 片源地址校验
 * 功能：片库和 Media3 共用当前 VPN 的路由判断，虚拟地址不作为公网地址使用。
 * 作者：Togata contributors
 * 创建日期：2026-12-25 09:38:38
 */
final class MobileDns implements Dns {
    private final ConnectivityManager networks;

    MobileDns(Context context) {
        networks = context.getApplicationContext().getSystemService(ConnectivityManager.class);
    }

    static boolean publicIp(InetAddress address) {
        byte[] b = address.getAddress();
        int offset = 0;
        if (b.length == 16) {
            boolean mapped = b[10] == -1 && b[11] == -1;
            for (int i = 0; i < 10; i++) mapped &= b[i] == 0;
            if (!mapped) {
                return (b[0] & 0xe0) == 0x20
                    && !(b[0] == 0x20 && b[1] == 1
                        && (b[2] == 0 && b[3] == 2 || b[2] == 13 && (b[3] & 255) == 184));
            }
            offset = 12;
        }
        int a = b[offset] & 255, c = b[offset + 1] & 255;
        return a > 0 && a < 224 && a != 10 && a != 127
            && !(a == 169 && c == 254 || a == 172 && c >= 16 && c <= 31
                || a == 192 && (c == 0 || c == 168) || a == 100 && c >= 64 && c <= 127
                || a == 198 && (c == 18 || c == 19));
    }

    private static boolean fakeIp(InetAddress address) {
        byte[] b = address.getAddress();
        if (b.length == 4) return (b[0] & 255) == 198 && (b[1] == 18 || b[1] == 19);
        return b[0] == 0x20 && b[1] == 1 && b[2] == 0 && b[3] == 2 && b[4] == 0 && b[5] == 0;
    }

    // Only the calling app's default VPN can own a synthetic DNS answer.
    // A more specific exclusion wins over a full-tunnel default route.
    boolean vpnRoutes(InetAddress address) {
        Network active = networks.getActiveNetwork();
        if (active == null) return false;
        NetworkCapabilities caps = networks.getNetworkCapabilities(active);
        if (caps == null || !caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) return false;
        LinkProperties link = networks.getLinkProperties(active);
        if (link == null) return false;
        RouteInfo best = null;
        for (RouteInfo route : link.getRoutes()) {
            if (route.matches(address) && (best == null ||
                route.getDestination().getPrefixLength() > best.getDestination().getPrefixLength())) {
                best = route;
            }
        }
        return best != null && (Build.VERSION.SDK_INT < 33 || best.getType() == RouteInfo.RTN_UNICAST);
    }

    @Override public List<InetAddress> lookup(String host) throws UnknownHostException {
        return select(Dns.SYSTEM.lookup(host));
    }

    List<InetAddress> select(List<InetAddress> answers) throws UnknownHostException {
        List<InetAddress> usable = new ArrayList<>();
        for (InetAddress address : answers) {
            if (publicIp(address)) usable.add(address);
            else if (!fakeIp(address)) throw new UnknownHostException("Non-public destination");
        }
        if (!usable.isEmpty()) return usable;
        for (InetAddress address : answers) {
            if (vpnRoutes(address)) usable.add(address);
        }
        if (usable.isEmpty()) throw new UnknownHostException("No public or VPN-routed address");
        return usable;
    }
}
