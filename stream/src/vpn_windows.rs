use std::net::IpAddr;
use std::ptr::{addr_of, null, null_mut};
use windows_sys::Win32::NetworkManagement::IpHelper::{
    FreeMibTable, GetBestRoute2, GetIfEntry2, GetIpForwardTable2, GetIpInterfaceEntry,
    IF_TYPE_ETHERNET_CSMACD, IF_TYPE_PPP, IF_TYPE_PROP_VIRTUAL, IF_TYPE_TUNNEL, MIB_IF_ROW2,
    MIB_IPFORWARD_ROW2, MIB_IPFORWARD_TABLE2, MIB_IPINTERFACE_ROW,
};
use windows_sys::Win32::NetworkManagement::Ndis::{
    IfOperStatusUp, MediaConnectStateConnected, NET_IF_ADMIN_STATUS_UP,
};
use windows_sys::Win32::Networking::WinSock::{
    AF_INET, AF_INET6, IN6_ADDR, IN6_ADDR_0, IN_ADDR, IN_ADDR_0, SOCKADDR_IN, SOCKADDR_IN6,
    SOCKADDR_INET,
};

fn synthetic(address: IpAddr) -> bool {
    match address {
        IpAddr::V4(ip) => matches!(ip.octets(), [198, 18 | 19, ..]),
        IpAddr::V6(ip) => matches!(ip.segments(), [0x2001, 2, 0, ..]),
    }
}

// Types alone cannot prove VPN ownership: virtual switches, PPPoE and IPv6
// transition tunnels can also be active. Limit acceptance to known adapters
// and refuse physical, disconnected, paused or unauthenticated interfaces.
fn trusted_adapter(row: &MIB_IF_ROW2) -> bool {
    const UNUSABLE_FLAGS: u8 = 0x01 | 0x08 | 0x10 | 0x20 | 0x40;
    if row.InterfaceAndOperStatusFlags._bitfield & UNUSABLE_FLAGS != 0
        || row.OperStatus != IfOperStatusUp
        || row.AdminStatus != NET_IF_ADMIN_STATUS_UP
        || row.MediaConnectState != MediaConnectStateConnected
    {
        return false;
    }
    let end = row.Description.iter().position(|v| *v == 0).unwrap_or(row.Description.len());
    let Ok(description) = String::from_utf16(&row.Description[..end]) else {
        return false;
    };
    let name = description.trim().to_ascii_lowercase();
    match row.Type {
        IF_TYPE_PROP_VIRTUAL | IF_TYPE_TUNNEL | IF_TYPE_PPP | IF_TYPE_ETHERNET_CSMACD => matches!(
            name.as_str(),
            "meta tunnel"
                | "wintun userspace tunnel"
                | "wireguard tunnel"
                | "openvpn data channel offload"
                | "tap-windows adapter v9"
                | "wan miniport (ikev2)"
                | "wan miniport (sstp)"
                | "wan miniport (l2tp)"
                | "wan miniport (pptp)"
        ),
        _ => false,
    }
}

fn sockaddr(address: IpAddr) -> SOCKADDR_INET {
    match address {
        IpAddr::V4(ip) => SOCKADDR_INET {
            Ipv4: SOCKADDR_IN {
                sin_family: AF_INET,
                sin_addr: IN_ADDR {
                    S_un: IN_ADDR_0 { S_addr: u32::from_ne_bytes(ip.octets()) },
                },
                ..Default::default()
            },
        },
        IpAddr::V6(ip) => SOCKADDR_INET {
            Ipv6: SOCKADDR_IN6 {
                sin6_family: AF_INET6,
                sin6_addr: IN6_ADDR { u: IN6_ADDR_0 { Byte: ip.octets() } },
                ..Default::default()
            },
        },
    }
}

fn address_of(value: &SOCKADDR_INET) -> Option<IpAddr> {
    // The family tag selects the active member returned by IP Helper.
    unsafe {
        match value.si_family {
            AF_INET => Some(value.Ipv4.sin_addr.S_un.S_addr.to_ne_bytes().into()),
            AF_INET6 => Some(value.Ipv6.sin6_addr.u.Byte.into()),
            _ => None,
        }
    }
}

fn matches_prefix(address: IpAddr, prefix: IpAddr, length: u8) -> bool {
    match (address, prefix) {
        (IpAddr::V4(a), IpAddr::V4(b)) if length <= 32 => {
            length == 0 || u32::from(a) >> (32 - length) == u32::from(b) >> (32 - length)
        }
        (IpAddr::V6(a), IpAddr::V6(b)) if length <= 128 => {
            length == 0 || u128::from(a) >> (128 - length) == u128::from(b) >> (128 - length)
        }
        _ => false,
    }
}

fn conflicting_route(
    best_prefix: u8,
    best_interface: u32,
    best_metric: u32,
    candidate_prefix: u8,
    candidate_interface: u32,
    candidate_metric: u32,
) -> bool {
    candidate_interface != best_interface
        && (candidate_prefix > best_prefix
            || candidate_prefix == best_prefix && candidate_metric <= best_metric)
}
fn interface(index: u32) -> Option<MIB_IF_ROW2> {
    let mut info = MIB_IF_ROW2 { InterfaceIndex: index, ..Default::default() };
    // A failed or concurrently removed interface is not trusted.
    (unsafe { GetIfEntry2(&mut info) } == 0 && info.InterfaceIndex == index).then_some(info)
}

fn metric(index: u32, family: u16) -> Option<u32> {
    let mut row = MIB_IPINTERFACE_ROW {
        Family: family,
        InterfaceIndex: index,
        ..Default::default()
    };
    (unsafe { GetIpInterfaceEntry(&mut row) } == 0 && row.Connected).then_some(row.Metric)
}

struct RouteTable(*mut MIB_IPFORWARD_TABLE2);

impl Drop for RouteTable {
    fn drop(&mut self) {
        unsafe { FreeMibTable(self.0.cast()) };
    }
}

fn unambiguous(address: IpAddr, best: &MIB_IPFORWARD_ROW2, family: u16) -> bool {
    let Some(best_metric) = metric(best.InterfaceIndex, family)
        .and_then(|value| value.checked_add(best.Metric))
    else {
        return false;
    };
    let mut ptr = null_mut();
    if unsafe { GetIpForwardTable2(family, &mut ptr) } != 0 || ptr.is_null() {
        return false;
    }
    let table = RouteTable(ptr);
    let count = unsafe { (*table.0).NumEntries } as usize;
    // Bound the slice even if the native API unexpectedly returns corrupt data.
    if count > 65_536 {
        return false;
    }
    let routes = unsafe {
        std::slice::from_raw_parts(addr_of!((*table.0).Table).cast::<MIB_IPFORWARD_ROW2>(), count)
    };
    let mut found = false;
    for route in routes {
        let Some(prefix) = address_of(&route.DestinationPrefix.Prefix) else {
            continue;
        };
        let length = route.DestinationPrefix.PrefixLength;
        if !matches_prefix(address, prefix, length) || route.ValidLifetime == 0 {
            continue;
        }
        if route.InterfaceIndex == best.InterfaceIndex
            && length == best.DestinationPrefix.PrefixLength
            && route.Metric == best.Metric
        {
            found = true;
        }
        if route.InterfaceIndex == best.InterfaceIndex || length < best.DestinationPrefix.PrefixLength {
            continue;
        }
        // A longer matching route, or an equal-cost route on a different
        // connected interface, makes the intended VPN route ambiguous.
        let Some(candidate_interface) = interface(route.InterfaceIndex) else {
            return false;
        };
        if candidate_interface.OperStatus != IfOperStatusUp
            || candidate_interface.AdminStatus != NET_IF_ADMIN_STATUS_UP
            || candidate_interface.MediaConnectState != MediaConnectStateConnected
        {
            continue;
        }
        let candidate_metric = if length > best.DestinationPrefix.PrefixLength {
            0
        } else if let Some(value) = metric(route.InterfaceIndex, family)
            .and_then(|value| value.checked_add(route.Metric))
        {
            value
        } else {
            return false;
        };
        if conflicting_route(
            best.DestinationPrefix.PrefixLength,
            best.InterfaceIndex,
            best_metric,
            length,
            route.InterfaceIndex,
            candidate_metric,
        ) {
            return false;
        }
    }
    found
}

/// Accept only a Fake-IP whose selected Windows route belongs to an active,
/// recognized VPN adapter. No network packets are sent by these API calls.
pub(crate) fn vpn_routes(address: IpAddr) -> bool {
    if !synthetic(address) {
        return false;
    }
    let destination = sockaddr(address);
    let family = match address {
        IpAddr::V4(_) => AF_INET,
        IpAddr::V6(_) => AF_INET6,
    };
    let mut best = MIB_IPFORWARD_ROW2::default();
    let mut source = SOCKADDR_INET::default();
    if unsafe { GetBestRoute2(null(), 0, null(), &destination, 0, &mut best, &mut source) } != 0
        || best.InterfaceIndex == 0
        || best.Loopback
        || best.ValidLifetime == 0
    {
        return false;
    }
    let Some(info) = interface(best.InterfaceIndex) else {
        return false;
    };
    if !trusted_adapter(&info) || !unambiguous(address, &best, family) {
        return false;
    }
    // Recheck the selected route and adapter after enumerating the route table.
    let mut check = MIB_IPFORWARD_ROW2::default();
    let mut check_source = SOCKADDR_INET::default();
    (unsafe { GetBestRoute2(null(), 0, null(), &destination, 0, &mut check, &mut check_source) }) == 0
        && check.InterfaceIndex == best.InterfaceIndex
        && check.DestinationPrefix.PrefixLength == best.DestinationPrefix.PrefixLength
        && check.Metric == best.Metric
        && !check.Loopback
        && interface(check.InterfaceIndex).is_some_and(|row| trusted_adapter(&row))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn adapter(description: &str, kind: u32) -> MIB_IF_ROW2 {
        let mut row = MIB_IF_ROW2::default();
        for (slot, value) in row.Description.iter_mut().zip(description.encode_utf16()) {
            *slot = value;
        }
        row.Type = kind;
        row.OperStatus = IfOperStatusUp;
        row.AdminStatus = NET_IF_ADMIN_STATUS_UP;
        row.MediaConnectState = MediaConnectStateConnected;
        row
    }

    #[test]
    fn accepts_only_synthetic_address_ranges() {
        for address in ["198.18.0.1", "198.19.255.254", "2001:2::1234"] {
            assert!(synthetic(address.parse().unwrap()), "{address}");
        }
        for address in ["198.17.255.255", "198.20.0.1", "2001:2:1::1", "10.0.0.1", "::1", "8.8.8.8"] {
            assert!(!synthetic(address.parse().unwrap()), "{address}");
        }
    }

    #[test]
    fn checks_adapter_identity_and_state() {
        let row = adapter("Meta Tunnel", IF_TYPE_PROP_VIRTUAL);
        assert!(trusted_adapter(&row));
        assert!(trusted_adapter(&adapter("WAN Miniport (IKEv2)", IF_TYPE_PPP)));
        assert!(!trusted_adapter(&adapter("Hyper-V Virtual Ethernet Adapter", IF_TYPE_PROP_VIRTUAL)));
        assert!(!trusted_adapter(&adapter("Microsoft Wi-Fi Direct Virtual Adapter", IF_TYPE_ETHERNET_CSMACD)));
        assert!(!trusted_adapter(&adapter("WAN Miniport (Network Monitor)", IF_TYPE_PPP)));
        let mut hardware = row;
        hardware.InterfaceAndOperStatusFlags._bitfield = 1;
        assert!(!trusted_adapter(&hardware));
        let mut disconnected = row;
        disconnected.MediaConnectState = 2;
        assert!(!trusted_adapter(&disconnected));
        let mut disabled = row;
        disabled.AdminStatus = 2;
        assert!(!trusted_adapter(&disabled));
        let mut paused = row;
        paused.InterfaceAndOperStatusFlags._bitfield = 0x20;
        assert!(!trusted_adapter(&paused));
    }

    #[test]
    fn sockaddr_and_prefix_checks_handle_both_families() {
        for value in ["198.18.23.45", "2001:2::1234"] {
            let address = value.parse().unwrap();
            assert_eq!(address_of(&sockaddr(address)), Some(address));
        }
        assert!(matches_prefix("198.18.23.45".parse().unwrap(), "198.18.0.0".parse().unwrap(), 15));
        assert!(!matches_prefix("198.18.23.45".parse().unwrap(), "198.19.0.0".parse().unwrap(), 16));
        assert!(matches_prefix("2001:2::1234".parse().unwrap(), "::".parse().unwrap(), 0));
        assert!(!matches_prefix("2001:2::1234".parse().unwrap(), "198.18.0.0".parse().unwrap(), 0));
    }

    #[test]
    fn rejects_competing_routes_and_specific_exclusions() {
        assert!(conflicting_route(0, 5, 50, 0, 6, 50));
        assert!(conflicting_route(0, 5, 50, 0, 6, 49));
        assert!(conflicting_route(0, 5, 50, 24, 6, 999));
        assert!(!conflicting_route(0, 5, 50, 0, 6, 51));
        assert!(!conflicting_route(8, 5, 50, 0, 6, 1));
        assert!(!conflicting_route(0, 5, 50, 24, 5, 0));
    }
    #[test]
    #[ignore = "Only checks system routes, sends no network traffic"]
    fn local_route_check() {
        println!("{} {}", vpn_routes("198.18.23.45".parse().unwrap()), vpn_routes("2001:2::1234".parse().unwrap()));
    }
}
