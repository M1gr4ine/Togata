use super::super::Inbound;
use super::*;
use std::net::Ipv6Addr;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
};

#[tokio::test]
async fn opt_in_and_loopback_never_start_mapping() -> Result<()> {
    let (off, listeners) = Inbound::bind(None, true, true);
    assert!(off.port.is_none() && listeners.is_none());
    assert_eq!(off.status, "off");
    assert_eq!(off.mapping_status(), "off");

    let (state, listeners) = Inbound::bind(Some(0..1), true, true);
    let port = state.port.unwrap();
    let listeners = listeners.unwrap();
    assert_ne!(port, 0);
    assert_eq!(state.mapping_status(), "off");
    assert!(state.cleanup.is_none());
    assert!(matches!(state.status, "ipv4" | "dual"));
    let _v4 = TcpStream::connect((Ipv4Addr::LOCALHOST, port)).await?;
    let (connection, peer) = timeout(Duration::from_secs(2), listeners.accept()).await??;
    assert!(peer.ip().is_loopback() && peer.is_ipv4());
    assert_eq!(connection.local_addr()?.port(), port);
    if state.status == "dual" {
        let _v6 = TcpStream::connect((Ipv6Addr::LOCALHOST, port)).await?;
        let (connection, peer) = timeout(Duration::from_secs(2), listeners.accept()).await??;
        assert!(peer.ip().is_loopback() && peer.is_ipv6());
        assert_eq!(connection.local_addr()?.port(), port);
    } else {
        assert!(TcpListener::bind((Ipv6Addr::LOCALHOST, port))
            .await
            .is_err());
    }
    Ok(())
}

#[tokio::test]
async fn rejected_handshake_frees_a_slot_at_capacity() -> Result<()> {
    let (state, listeners) = Inbound::bind(Some(0..1), true, false);
    let addr = (Ipv4Addr::LOCALHOST, state.port.unwrap());
    let listeners = listeners.unwrap();
    let (started, mut rx) = tokio::sync::mpsc::unbounded_channel();
    let serve = listeners.serve(|mut stream, _| {
        started.send(()).unwrap();
        async move {
            // EOF stands in for a peer failing the handshake.
            let _ = stream.read_u8().await;
        }
    });
    let exercise = async {
        let mut peers = Vec::new();
        for _ in 0..32 {
            peers.push(TcpStream::connect(addr).await?);
            rx.recv().await.unwrap();
        }
        let _waiting = TcpStream::connect(addr).await?;
        assert!(timeout(Duration::from_millis(30), rx.recv()).await.is_err());
        drop(peers.pop());
        rx.recv().await.unwrap();
        Ok::<_, anyhow::Error>(())
    };
    tokio::select! {
        _ = serve => bail!("listener terminated"),
        result = timeout(Duration::from_secs(3), exercise) => result?,
    }
}

#[tokio::test]
async fn occupied_ipv4_port_does_not_get_announced() -> Result<()> {
    let occupied = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await?;
    let port = occupied.local_addr()?.port();
    let (state, listeners) = Inbound::bind(Some(port..port.saturating_add(1)), true, true);
    assert!(state.port.is_none() && listeners.is_none());
    assert_eq!(state.status, "failed");
    assert_eq!(state.mapping_status(), "off");
    Ok(())
}

#[test]
fn only_the_literal_private_gateway_is_allowed() {
    let gateway = Ipv4Addr::new(192, 168, 0, 1);
    assert!(allowed(
        &Url::parse("http://192.168.0.1:5000/device").unwrap(),
        gateway
    ));
    for url in [
        "http://other.invalid/control",
        "http://192.168.0.2/control",
        "http://127.0.0.1/control",
        "https://192.168.0.1/control",
        "http://device@192.168.0.1/control",
        "http://192.168.0.1:0/control",
        "http://169.254.169.254/control",
        "http://[::1]/control",
    ] {
        assert!(!allowed(&Url::parse(url).unwrap(), gateway));
    }
    let location = Url::parse("http://192.168.0.1/device").unwrap();
    for (control, valid) in [
        ("/control", true),
        ("//other.invalid/control", false),
        ("http://192.168.0.1:8080/control", false),
    ] {
        let xml = format!(
            "<root><device><deviceType>IGD</deviceType><serviceList><service>\
            <serviceType>{SERVICE}</serviceType><controlURL>{control}</controlURL>\
            <SCPDURL>/scpd</SCPDURL></service></serviceList></device></root>"
        );
        let root = quick_xml::de::from_str(&xml).unwrap();
        assert_eq!(control_endpoint(&root, &location, gateway).is_some(), valid);
    }
}

#[test]
fn darwin_requires_an_unambiguous_unscoped_default() {
    let mut row = [0u8; 92 + 16 + 16 + 4];
    row[..2].copy_from_slice(&128u16.to_ne_bytes());
    row[2] = 5;
    row[4..6].copy_from_slice(&3u16.to_ne_bytes());
    row[8..12].copy_from_slice(&3u32.to_ne_bytes());
    row[12..16].copy_from_slice(&7u32.to_ne_bytes());
    row[92..94].copy_from_slice(&[16, 2]);
    row[108..110].copy_from_slice(&[16, 2]);
    row[112..116].copy_from_slice(&[192, 168, 1, 1]);
    let parse = gateway::darwin_default;
    assert_eq!(parse(&row), Some((Ipv4Addr::new(192, 168, 1, 1), 3)));
    assert!(parse(&[row, row].concat()).is_none());
    assert!(parse(&row[..126]).is_none());
    row[8..12].copy_from_slice(&0x0100_0003u32.to_ne_bytes());
    assert!(parse(&row).is_none());
    row[8..12].copy_from_slice(&3u32.to_ne_bytes());
    row[124] = 8;
    assert!(parse(&row).is_none());
}

#[derive(Clone, Copy)]
enum Reply {
    Free,
    Add,
    Ours,
    Foreign,
    Permanent,
    Delete,
    Redirect,
    Oversized,
}

async fn serve(
    listener: &TcpListener,
    steps: &[Reply],
    cancel: Option<&CancellationToken>,
) -> Result<()> {
    for step in steps {
        let (mut stream, peer) = listener.accept().await?;
        assert!(peer.ip().is_loopback());
        let mut data = Vec::new();
        let mut buf = [0u8; 1024];
        loop {
            let n = stream.read(&mut buf).await?;
            ensure!(n > 0 && data.len() < 8192, "invalid mock request");
            data.extend_from_slice(&buf[..n]);
            if data.ends_with(b"</s:Envelope>") {
                break;
            }
        }
        let request = std::str::from_utf8(&data)?;
        assert!(request.contains("<NewExternalPort>53210</NewExternalPort>"));
        assert!(request.contains("<NewProtocol>TCP</NewProtocol>"));
        let action = match step {
            Reply::Add => ADD,
            Reply::Delete => DELETE,
            _ => GET,
        };
        assert!(request.contains(&format!("#{action}\"")));
        let mut status = "200 OK";
        let body = match step {
            Reply::Free => {
                status = "500 Internal Server Error";
                "<s:Fault><detail><UPnPError><errorCode>714</errorCode></UPnPError></detail></s:Fault>".to_string()
            }
            Reply::Add => {
                assert!(request.contains("<NewLeaseDuration>120</NewLeaseDuration>"));
                assert!(request.contains("<NewInternalClient>127.0.0.1</NewInternalClient>"));
                if let Some(stop) = cancel {
                    stop.cancel();
                }
                "<u:AddPortMappingResponse/>".to_string()
            }
            Reply::Delete => "<u:DeletePortMappingResponse/>".to_string(),
            Reply::Redirect => {
                status = "302 Found\r\nLocation: /elsewhere";
                String::new()
            }
            Reply::Oversized => " ".repeat(17 * 1024),
            Reply::Ours | Reply::Foreign | Reply::Permanent => {
                let tag = if matches!(step, Reply::Foreign) {
                    "other"
                } else {
                    "fixture"
                };
                let duration = if matches!(step, Reply::Permanent) {
                    0
                } else {
                    115
                };
                format!(
                    "<u:GetSpecificPortMappingEntryResponse>\
                    <NewInternalClient>127.0.0.1</NewInternalClient>\
                    <NewInternalPort>53210</NewInternalPort><NewEnabled>1</NewEnabled>\
                    <NewPortMappingDescription>{tag}</NewPortMappingDescription>\
                    <NewLeaseDuration>{duration}</NewLeaseDuration>\
                    </u:GetSpecificPortMappingEntryResponse>"
                )
            }
        };
        let xml = format!(
            "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" \
            xmlns:u=\"{SERVICE}\"><s:Body>{body}</s:Body></s:Envelope>"
        );
        let response = format!(
            "HTTP/1.1 {status}\r\nConnection: close\r\nContent-Length: {}\r\n\r\n{xml}",
            xml.len()
        );
        stream.write_all(response.as_bytes()).await?;
    }
    Ok(())
}

async fn simulate(steps: &[Reply], cancel_during_add: bool, success: bool) -> Result<()> {
    let local = Ipv4Addr::LOCALHOST;
    let mock = TcpListener::bind((local, 0)).await?;
    let stop = CancellationToken::new();
    let state = RwLock::new("pending");
    let lease = Lease {
        client: client(local)?,
        local,
        control: Url::parse(&format!("http://{}/soap", mock.local_addr()?))?,
        port: 53210,
        tag: "fixture".into(),
        same_network: || true,
    };
    let exercise = async {
        let driver = async {
            if success && !cancel_during_add {
                while *state.read() != "mapped" {
                    tokio::task::yield_now().await;
                }
                stop.cancel();
            }
        };
        let (server, result, ()) = tokio::join!(
            serve(&mock, steps, cancel_during_add.then_some(&stop)),
            lease.maintain(&stop, &state),
            driver,
        );
        server?;
        assert_eq!(result.is_ok(), success, "{result:?}");
        assert!(timeout(Duration::from_millis(50), mock.accept())
            .await
            .is_err());
        Ok::<_, anyhow::Error>(())
    };
    timeout(Duration::from_secs(4), exercise).await?
}

#[tokio::test]
async fn conditional_cleanup_including_cancellation_during_add() -> Result<()> {
    use Reply::*;
    for during in [false, true] {
        simulate(&[Free, Add, Ours, Ours, Delete], during, true).await?;
    }
    Ok(())
}

#[tokio::test]
async fn refuses_conflicts_redirects_oversize_and_permanent_leases() -> Result<()> {
    use Reply::*;
    for response in [Foreign, Redirect, Oversized] {
        simulate(&[response], false, false).await?;
    }
    simulate(&[Free, Add, Ours, Foreign], true, false).await?;
    simulate(&[Free, Add, Permanent, Permanent, Delete], false, false).await
}
