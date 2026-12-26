use std::net::IpAddr;

const IFF_UP: u32 = 0x1;
const IFF_LOOPBACK: u32 = 0x8;
const IFF_POINTOPOINT: u32 = 0x10;

fn fake_ip(address: IpAddr) -> bool {
    match address {
        IpAddr::V4(ip) => matches!(ip.octets(), [198, 18 | 19, ..]),
        IpAddr::V6(ip) => matches!(ip.segments(), [0x2001, 2, 0, ..]),
    }
}

// utun identifies Apple's kernel tunnel interface. Restricting the name,
// flags, and unique source-address match avoids accepting ordinary interfaces.
fn is_tunnel(name: &[u8], flags: u32) -> bool {
    let Some(number) = name.strip_prefix(b"utun") else {
        return false;
    };
    !number.is_empty()
        && number.iter().all(u8::is_ascii_digit)
        && flags & (IFF_UP | IFF_POINTOPOINT) == (IFF_UP | IFF_POINTOPOINT)
        && flags & IFF_LOOPBACK == 0
}

#[derive(Default)]
struct Matches {
    count: usize,
    tunnel: bool,
}

impl Matches {
    fn record(&mut self, name: &[u8], flags: u32) {
        self.count += 1;
        self.tunnel = is_tunnel(name, flags);
    }

    fn allowed(&self) -> bool {
        self.count == 1 && self.tunnel
    }
}

/// Check the kernel-selected UDP route without sending a datagram. The
/// selected source must belong to one unambiguous active utun interface.
/// Fail closed on an absent route, missing address, or ambiguous interface.
#[cfg(target_vendor = "apple")]
pub(crate) fn vpn_routes(address: IpAddr) -> bool {
    use std::ffi::CStr;
    use std::mem::size_of;
    use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr, UdpSocket};
    use std::ptr;

    if !fake_ip(address) {
        return false;
    }

    let bind = match address {
        IpAddr::V4(_) => SocketAddr::new(Ipv4Addr::UNSPECIFIED.into(), 0),
        IpAddr::V6(_) => SocketAddr::new(Ipv6Addr::UNSPECIFIED.into(), 0),
    };
    let Ok(socket) = UdpSocket::bind(bind) else {
        return false;
    };
    // connect() on a datagram socket only selects a route and source address.
    // No send() or receive() is performed.
    if socket.connect(SocketAddr::new(address, 443)).is_err() {
        return false;
    }
    let Ok(local) = socket.local_addr() else {
        return false;
    };
    let source = local.ip();
    if source.is_unspecified() || source.is_loopback() {
        return false;
    }

    struct InterfaceList(*mut libc::ifaddrs);
    impl Drop for InterfaceList {
        fn drop(&mut self) {
            unsafe { libc::freeifaddrs(self.0) };
        }
    }

    let mut head: *mut libc::ifaddrs = ptr::null_mut();
    if unsafe { libc::getifaddrs(&mut head) } != 0 || head.is_null() {
        return false;
    }
    let interfaces = InterfaceList(head);
    let mut entry = interfaces.0;
    let mut matches = Matches::default();
    while !entry.is_null() {
        // The list and its sockaddr buffers remain valid until freeifaddrs.
        let item = unsafe { &*entry };
        if !item.ifa_addr.is_null() && !item.ifa_name.is_null() {
            let sockaddr = unsafe { &*item.ifa_addr };
            let address = match sockaddr.sa_family as libc::c_int {
                libc::AF_INET if usize::from(sockaddr.sa_len) >= size_of::<libc::sockaddr_in>() => {
                    let addr = unsafe { &*item.ifa_addr.cast::<libc::sockaddr_in>() };
                    Some(IpAddr::V4(Ipv4Addr::from(addr.sin_addr.s_addr.to_ne_bytes())))
                }
                libc::AF_INET6 if usize::from(sockaddr.sa_len) >= size_of::<libc::sockaddr_in6>() => {
                    let addr = unsafe { &*item.ifa_addr.cast::<libc::sockaddr_in6>() };
                    Some(IpAddr::V6(Ipv6Addr::from(addr.sin6_addr.s6_addr)))
                }
                _ => None,
            };
            if address == Some(source) {
                let name = unsafe { CStr::from_ptr(item.ifa_name) }.to_bytes();
                matches.record(name, item.ifa_flags);
            }
        }
        entry = item.ifa_next;
    }
    matches.allowed()
}

// CFNetwork resolves per-origin exceptions on both iOS and macOS. Do not
// download or evaluate PAC scripts here, and never skip past an unsupported
// first entry to a later DIRECT fallback.
#[cfg(target_vendor = "apple")]
pub(crate) fn system_proxy(origin: &str) -> Option<String> {
    use std::ffi::{CStr, c_char, c_void};
    use std::ptr::null;

    type Object = *const c_void;
    const UTF8: u32 = 0x0800_0100;
    const SINT32: isize = 3;

    #[link(name = "CoreFoundation", kind = "framework")]
    unsafe extern "C" {
        fn CFRelease(value: Object);
        fn CFEqual(a: Object, b: Object) -> u8;
        fn CFGetTypeID(value: Object) -> usize;
        fn CFDictionaryGetTypeID() -> usize;
        fn CFDictionaryGetValue(dict: Object, key: Object) -> Object;
        fn CFDictionaryContainsKey(dict: Object, key: Object) -> u8;
        fn CFStringGetTypeID() -> usize;
        fn CFStringGetCString(s: Object, buf: *mut c_char, size: isize, encoding: u32) -> u8;
        fn CFStringGetLength(s: Object) -> isize;
        fn CFNumberGetTypeID() -> usize;
        fn CFNumberGetValue(number: Object, kind: isize, output: *mut i32) -> u8;
        fn CFArrayGetCount(array: Object) -> isize;
        fn CFArrayGetValueAtIndex(array: Object, index: isize) -> Object;
        fn CFURLCreateWithBytes(
            allocator: Object,
            bytes: *const u8,
            count: isize,
            encoding: u32,
            base: Object,
        ) -> Object;
    }

    #[link(name = "CFNetwork", kind = "framework")]
    unsafe extern "C" {
        fn CFNetworkCopySystemProxySettings() -> Object;
        fn CFNetworkCopyProxiesForURL(url: Object, settings: Object) -> Object;
        static kCFProxyTypeKey: Object;
        static kCFProxyTypeNone: Object;
        static kCFProxyTypeHTTP: Object;
        static kCFProxyTypeHTTPS: Object;
        static kCFProxyHostNameKey: Object;
        static kCFProxyPortNumberKey: Object;
        static kCFProxyUsernameKey: Object;
        static kCFProxyPasswordKey: Object;
    }

    struct Owned(Object);
    impl Owned {
        fn new(value: Object) -> Option<Self> {
            (!value.is_null()).then(|| Self(value))
        }
    }
    impl Drop for Owned {
        fn drop(&mut self) {
            unsafe { CFRelease(self.0) };
        }
    }

    // Create/Copy values are released on all exits. The dictionary and its
    // borrowed values remain alive until the containing array is released.
    unsafe {
        let url = Owned::new(CFURLCreateWithBytes(
            null(), origin.as_ptr(), origin.len().try_into().ok()?, UTF8, null(),
        ))?;
        let settings = Owned::new(CFNetworkCopySystemProxySettings())?;
        let choices = Owned::new(CFNetworkCopyProxiesForURL(url.0, settings.0))?;
        if CFArrayGetCount(choices.0) <= 0 {
            return None;
        }
        let first = CFArrayGetValueAtIndex(choices.0, 0);
        if first.is_null() || CFGetTypeID(first) != CFDictionaryGetTypeID() {
            return None;
        }
        let field = |key| CFDictionaryGetValue(first, key);
        let kind = field(kCFProxyTypeKey);
        if kind.is_null() {
            return None;
        }
        if CFEqual(kind, kCFProxyTypeNone) != 0 {
            return Some("DIRECT".to_owned());
        }
        if (CFEqual(kind, kCFProxyTypeHTTP) == 0 && CFEqual(kind, kCFProxyTypeHTTPS) == 0)
            || CFDictionaryContainsKey(first, kCFProxyUsernameKey) != 0
            || CFDictionaryContainsKey(first, kCFProxyPasswordKey) != 0
        {
            return None;
        }
        let host = field(kCFProxyHostNameKey);
        let number = field(kCFProxyPortNumberKey);
        let mut buf = [0 as c_char; 256];
        let mut port = 0;
        if host.is_null() || CFGetTypeID(host) != CFStringGetTypeID()
            || number.is_null() || CFGetTypeID(number) != CFNumberGetTypeID()
            || CFStringGetCString(host, buf.as_mut_ptr(), buf.len() as isize, UTF8) == 0
            || CFNumberGetValue(number, SINT32, &mut port) == 0
            || !(1..=65535).contains(&port)
        {
            return None;
        }
        let value = CStr::from_ptr(buf.as_ptr()).to_str().ok()?;
        if !value.is_ascii() || value.len() as isize != CFStringGetLength(host) {
            return None;
        }
        if value.parse::<std::net::Ipv6Addr>().is_ok() {
            Some(format!("http://[{value}]:{port}"))
        } else {
            Some(format!("http://{value}:{port}"))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_supported_synthetic_ranges_are_eligible() {
        for ip in ["198.18.0.0", "198.19.255.255", "2001:2::", "2001:2:0:ffff::1"] {
            assert!(fake_ip(ip.parse().unwrap()), "{ip}");
        }
        for ip in ["198.17.255.255", "198.20.0.0", "2001:2:1::", "::1", "10.0.0.1", "8.8.8.8"] {
            assert!(!fake_ip(ip.parse().unwrap()), "{ip}");
        }
    }

    #[test]
    fn only_active_unambiguous_apple_tunnels_are_accepted() {
        let flags = IFF_UP | IFF_POINTOPOINT;
        assert!(is_tunnel(b"utun0", flags));
        assert!(is_tunnel(b"utun123", flags));
        for name in [b"en0".as_slice(), b"ppp0", b"utun", b"utunx", b"utun1bad"] {
            assert!(!is_tunnel(name, flags));
        }
        assert!(!is_tunnel(b"utun1", 0));
        assert!(!is_tunnel(b"utun1", IFF_UP));
        assert!(!is_tunnel(b"utun1", flags | IFF_LOOPBACK));
        let mut hits = Matches::default();
        assert!(!hits.allowed());
        hits.record(b"utun0", flags);
        assert!(hits.allowed());
        hits.record(b"en0", IFF_UP);
        assert!(!hits.allowed());
    }
}
