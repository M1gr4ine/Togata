//! Read-only default route checks for the opt-in LAN mapper.
use std::net::{IpAddr, Ipv4Addr, UdpSocket};

pub(super) type Lookup = fn() -> Option<Ipv4Addr>;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) struct Route {
    pub(super) gateway: Ipv4Addr,
    pub(super) local: Ipv4Addr,
}

impl Route {
    pub(super) fn current(lookup: Lookup) -> Option<Self> {
        let gateway = lookup().filter(Ipv4Addr::is_private)?;
        // The upstream helper traces every adapter address. Do not include
        // an interface inventory in the application's diagnostic logs.
        let local = tracing::dispatcher::with_default(&tracing::Dispatch::none(), || {
            librqbit_upnp::get_local_ip_relative_to((gateway, 1900).into())
        });
        let IpAddr::V4(local) = local.ok()? else {
            return None;
        };
        if !local.is_private() || local == gateway {
            return None;
        }
        // UDP connect only selects a source, without sending packets. Reject
        // a different egress for either half of a split default route.
        for dest in [
            gateway,
            Ipv4Addr::new(192, 0, 2, 1),
            Ipv4Addr::new(100, 64, 0, 1),
        ] {
            let socket = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0)).ok()?;
            socket.connect((dest, 443)).ok()?;
            if socket.local_addr().ok()?.ip() != IpAddr::V4(local) {
                return None;
            }
        }
        Some(Self { gateway, local })
    }
}

#[cfg(windows)]
pub(super) fn system() -> Option<Ipv4Addr> {
    use std::ptr::null;
    use windows_sys::Win32::{
        NetworkManagement::IpHelper::{
            GetBestRoute2, GetIfEntry2, IF_TYPE_ETHERNET_CSMACD, IF_TYPE_IEEE80211, MIB_IF_ROW2,
            MIB_IPFORWARD_ROW2,
        },
        Networking::WinSock::{AF_INET, IN_ADDR, IN_ADDR_0, SOCKADDR_IN, SOCKADDR_INET},
    };

    let dest = SOCKADDR_INET {
        Ipv4: SOCKADDR_IN {
            sin_family: AF_INET,
            sin_addr: IN_ADDR {
                S_un: IN_ADDR_0 {
                    S_addr: u32::from_ne_bytes([192, 0, 2, 1]),
                },
            },
            ..Default::default()
        },
    };
    let mut route = MIB_IPFORWARD_ROW2::default();
    let mut source = SOCKADDR_INET::default();
    // IP Helper fills both output records. Only read the IPv4 union after
    // checking its family tag. A more-specific route is not the default.
    unsafe {
        if GetBestRoute2(null(), 0, null(), &dest, 0, &mut route, &mut source) != 0
            || route.DestinationPrefix.PrefixLength != 0
            || route.NextHop.si_family != AF_INET
            || route.Loopback
        {
            return None;
        }
        let mut adapter = MIB_IF_ROW2 {
            InterfaceLuid: route.InterfaceLuid,
            ..Default::default()
        };
        // HardwareInterface is bit zero of InterfaceAndOperStatusFlags.
        if GetIfEntry2(&mut adapter) != 0
            || !matches!(adapter.Type, IF_TYPE_ETHERNET_CSMACD | IF_TYPE_IEEE80211)
            || adapter.InterfaceAndOperStatusFlags._bitfield & 1 == 0
        {
            return None;
        }
        Some(Ipv4Addr::from(
            route.NextHop.Ipv4.sin_addr.S_un.S_addr.to_ne_bytes(),
        ))
    }
}

#[cfg(target_vendor = "apple")]
pub(super) fn system() -> Option<Ipv4Addr> {
    use std::{ffi::CStr, ptr::null_mut};
    let mut mib = [
        libc::CTL_NET,
        libc::PF_ROUTE,
        0,
        libc::AF_INET,
        libc::NET_RT_DUMP,
        0,
    ];
    let mut size = 0;
    // Read-only sysctl: no new value. A changing routing table, denied access
    // or an oversized snapshot all disable forwarding for this session.
    unsafe {
        if libc::sysctl(mib.as_mut_ptr(), 6, null_mut(), &mut size, null_mut(), 0) != 0
            || !(1..=2 * 1024 * 1024).contains(&size)
        {
            return None;
        }
        let mut buf = vec![0u8; size];
        if libc::sysctl(
            mib.as_mut_ptr(),
            6,
            buf.as_mut_ptr().cast(),
            &mut size,
            null_mut(),
            0,
        ) != 0
        {
            return None;
        }
        let (ip, index) = darwin_default(buf.get(..size)?)?;
        let mut name = [0; libc::IF_NAMESIZE];
        if libc::if_indextoname(index.into(), name.as_mut_ptr()).is_null() {
            return None;
        }
        let name = CStr::from_ptr(name.as_ptr()).to_bytes();
        let index = name.strip_prefix(b"en")?;
        (!index.is_empty() && index.iter().all(u8::is_ascii_digit)).then_some(ip)
    }
}

// Darwin net/route.h v5, NET_RT_DUMP (rt_msghdr, not rt_msghdr2).
// libc only exposes rt_msghdr on macOS. Decode native-endian fields from
// checked slices on both Apple targets, avoiding unaligned struct casts.
#[cfg(any(target_vendor = "apple", test))]
pub(super) fn darwin_default(mut table: &[u8]) -> Option<(Ipv4Addr, u16)> {
    const HEADER: usize = 36 + 14 * 4; // fixed fields plus rt_metrics
    const ROUTED: u32 = 1 | 2; // UP, GATEWAY
    const EXCLUDE: u32 = 4 | 8 | 0x1000 | 0x0100_0000; // HOST, REJECT, BLACKHOLE, IFSCOPE
    let mut found = None;
    while !table.is_empty() {
        let len = u16::from_ne_bytes(table.get(..2)?.try_into().ok()?) as usize;
        let row = table.get(..len)?;
        if row.len() < HEADER || row[2] != 5 {
            return None;
        }
        table = &table[len..];
        let flags = u32::from_ne_bytes(row[8..12].try_into().ok()?);
        let addrs = u32::from_ne_bytes(row[12..16].try_into().ok()?);
        if flags & (ROUTED | EXCLUDE) != ROUTED || addrs & 7 != 7 {
            continue;
        }
        let dest = row.get(HEADER..)?;
        if dest.get(..2)? != [16, 2] || dest.get(4..8)? != [0; 4] {
            continue;
        }
        let hop = dest.get(16..)?;
        if hop.get(..2)? != [16, 2] {
            continue;
        }
        // The default netmask is often encoded as a zero-length sockaddr.
        let mask = hop.get(16..)?;
        let mask_len = usize::from(*mask.first()?);
        if mask_len > 16 || (mask_len > 4 && mask.get(4..mask_len)?.iter().any(|v| *v != 0)) {
            continue;
        }
        let gateway = Ipv4Addr::from(<[u8; 4]>::try_from(hop.get(4..8)?).ok()?);
        let index = u16::from_ne_bytes(row[4..6].try_into().ok()?);
        if index == 0 || found.replace((gateway, index)).is_some() {
            return None;
        }
    }
    found
}

#[cfg(not(any(windows, target_vendor = "apple")))]
pub(super) fn system() -> Option<Ipv4Addr> {
    // Android supplies the active network's route via ConnectivityManager.
    None
}
