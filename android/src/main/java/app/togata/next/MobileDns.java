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

    boolean vpnRoutes(byte[] address) throws UnknownHostException {
        return vpnRoutes(InetAddress.getByAddress(address));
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
        RouteInfo best = null;
        for (RouteInfo route : link.getRoutes()) {
            if (route.matches(address) && (best == null ||
                route.getDestination().getPrefixLength() > best.getDestination().getPrefixLength())) {
                best = route;
            }
        }
        return best != null && (Build.VERSION.SDK_INT < 33 || best.getType() == RouteInfo.RTN_UNICAST);
    }
}
