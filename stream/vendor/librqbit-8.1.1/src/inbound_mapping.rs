//! librqbit-upnp's run_forever cannot report or delete a lease. Reuse its
//! SSDP and device formats, with a bounded lifetime and ownership checks.
use super::gateway::{self, Lookup, Route};
use anyhow::{bail, ensure, Context, Result};
use librqbit_upnp::{RootDesc, SSDP_SEARCH_WAN_IPCONNECTION_ST as SERVICE};
use parking_lot::RwLock;
use reqwest::{redirect::Policy, Client, Response, StatusCode};
use serde::{de::DeserializeOwned, Deserialize};
use std::{net::Ipv4Addr, time::Duration};
use tokio::{net::UdpSocket, time::timeout};
use tokio_util::sync::CancellationToken;
use url::{Host, Url};

const LEASE: u32 = 120;
const GET: &str = "GetSpecificPortMappingEntry";
const ADD: &str = "AddPortMapping";
const DELETE: &str = "DeletePortMapping";

fn allowed(url: &Url, gateway: Ipv4Addr) -> bool {
    gateway.is_private()
        && url.scheme() == "http"
        && url.host() == Some(Host::Ipv4(gateway))
        && url.port() != Some(0)
        && url.username().is_empty()
        && url.password().is_none()
        && url.fragment().is_none()
}

fn client(local: Ipv4Addr) -> Result<Client> {
    // LAN control only. Never send a device URL to a system HTTP proxy.
    Ok(Client::builder()
        .local_address(std::net::IpAddr::V4(local))
        .no_proxy()
        .redirect(Policy::none())
        .timeout(Duration::from_millis(1500))
        .build()?)
}

async fn xml<T: DeserializeOwned>(mut response: Response, limit: usize) -> Result<T> {
    ensure!(
        response.content_length().unwrap_or(0) <= limit as u64,
        "oversized XML"
    );
    let mut body = Vec::new();
    while let Some(chunk) = response.chunk().await? {
        ensure!(chunk.len() <= limit - body.len(), "oversized XML");
        body.extend_from_slice(&chunk);
    }
    // Bound recursion before deserializing nested device lists.
    let mut reader = quick_xml::Reader::from_reader(body.as_slice());
    let mut depth = 0u32;
    loop {
        use quick_xml::events::Event;
        match reader.read_event()? {
            Event::Start(_) if depth < 32 => depth += 1,
            Event::End(_) if depth > 0 => depth -= 1,
            Event::Eof if depth == 0 => break,
            Event::Start(_) | Event::End(_) | Event::DocType(_) | Event::Eof => {
                bail!("invalid XML")
            }
            _ => {}
        }
    }
    Ok(quick_xml::de::from_reader(body.as_slice())?)
}

fn control_endpoint(root: &RootDesc, location: &Url, gateway: Ipv4Addr) -> Option<Url> {
    let mut devices: Vec<_> = root.devices.iter().collect();
    while let Some(device) = devices.pop() {
        devices.extend(&device.device_list.devices);
        for service in &device.service_list.services {
            if service.service_type == SERVICE && !service.control_url.is_empty() {
                let url = location.join(&service.control_url).ok()?;
                if allowed(&url, gateway) && url.origin() == location.origin() {
                    return Some(url);
                }
            }
        }
    }
    None
}

async fn discover(route: Route, lookup: Lookup) -> Result<(Client, Url)> {
    // Unicast only to the verified gateway. Ignore all other SSDP responders.
    let endpoint = std::net::SocketAddr::from((route.gateway, 1900));
    let socket = UdpSocket::bind((route.local, 0)).await?;
    let request = librqbit_upnp::make_ssdp_search_request(SERVICE)
        .replace("239.255.255.250:1900", &format!("{endpoint}"));
    socket.send_to(request.as_bytes(), endpoint).await?;
    let mut buffer = [0u8; 2048];
    for _ in 0..8 {
        let (n, from) = socket.recv_from(&mut buffer).await?;
        if from.ip() != route.gateway || n == buffer.len() {
            continue;
        }
        // The parser normally traces the complete response and device URL.
        let reply = tracing::dispatcher::with_default(&tracing::Dispatch::none(), || {
            librqbit_upnp::parse_upnp_discover_response(&buffer[..n], from)
        });
        let Ok(reply) = reply else {
            continue;
        };
        if !allowed(&reply.location, route.gateway) {
            continue;
        }
        ensure!(Route::current(lookup) == Some(route), "network changed");
        let client = client(route.local)?;
        let response = client.get(reply.location.clone()).send().await?;
        ensure!(response.status() == StatusCode::OK, "device unavailable");
        let root = xml(response, 128 * 1024).await?;
        let control = control_endpoint(&root, &reply.location, route.gateway)
            .context("no local WAN service")?;
        return Ok((client, control));
    }
    bail!("gateway discovery failed")
}

#[derive(Deserialize)]
struct Envelope {
    #[serde(rename = "Body")]
    body: Body,
}

#[derive(Deserialize)]
struct Body {
    #[serde(rename = "$value")]
    action: Action,
}

#[derive(Deserialize)]
enum Action {
    GetSpecificPortMappingEntryResponse(Entry),
    AddPortMappingResponse,
    DeletePortMappingResponse,
    Fault(Fault),
}

#[derive(Deserialize)]
struct Fault {
    detail: Detail,
}

#[derive(Deserialize)]
struct Detail {
    #[serde(rename = "UPnPError")]
    error: UpnpError,
}

#[derive(Deserialize)]
struct UpnpError {
    #[serde(rename = "errorCode")]
    code: u16,
}

#[derive(Deserialize)]
#[serde(rename_all = "PascalCase")]
struct Entry {
    new_internal_client: Ipv4Addr,
    new_internal_port: u16,
    new_port_mapping_description: String,
    new_enabled: String,
    new_lease_duration: u32,
}

struct Lease<F> {
    client: Client,
    control: Url,
    local: Ipv4Addr,
    port: u16,
    tag: String,
    same_network: F,
}

impl<F: Fn() -> bool> Lease<F> {
    async fn soap(&self, action: &str) -> Result<Option<Entry>> {
        ensure!((self.same_network)(), "network changed");
        let port = self.port;
        let mut fields = format!(
            "<NewRemoteHost/><NewExternalPort>{port}</NewExternalPort><NewProtocol>TCP</NewProtocol>"
        );
        if action == ADD {
            fields.push_str(&format!(
                "<NewInternalPort>{port}</NewInternalPort>\
                 <NewInternalClient>{}</NewInternalClient><NewEnabled>1</NewEnabled>\
                 <NewPortMappingDescription>{}</NewPortMappingDescription>\
                 <NewLeaseDuration>{LEASE}</NewLeaseDuration>",
                self.local, self.tag
            ));
        }
        let body = format!(
            r#"<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"
                s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
                <s:Body><u:{action} xmlns:u="{SERVICE}">{fields}</u:{action}></s:Body>
            </s:Envelope>"#
        );
        let response = self
            .client
            .post(self.control.clone())
            .header("Content-Type", "text/xml; charset=\"utf-8\"")
            .header("SOAPAction", format!("\"{SERVICE}#{action}\""))
            .body(body)
            .send()
            .await?;
        let status = response.status();
        let envelope: Envelope = xml(response, 16 * 1024).await?;
        match (action, status, envelope.body.action) {
            (GET, StatusCode::OK, Action::GetSpecificPortMappingEntryResponse(entry)) => {
                Ok(Some(entry))
            }
            // Only NoSuchEntryInArray confirms this port is free.
            (GET, StatusCode::INTERNAL_SERVER_ERROR, Action::Fault(f))
                if f.detail.error.code == 714 =>
            {
                Ok(None)
            }
            (ADD, StatusCode::OK, Action::AddPortMappingResponse)
            | (DELETE, StatusCode::OK, Action::DeletePortMappingResponse) => Ok(None),
            _ => bail!("gateway refused request"),
        }
    }

    async fn owned(&self) -> Result<Option<Entry>> {
        let Some(entry) = self.soap(GET).await? else {
            return Ok(None);
        };
        ensure!(
            entry.new_internal_client == self.local
                && entry.new_internal_port == self.port
                && entry.new_port_mapping_description == self.tag,
            "mapping belongs to another client"
        );
        Ok(Some(entry))
    }

    async fn maintain(
        &self,
        stop: &CancellationToken,
        status: &RwLock<&'static str>,
    ) -> Result<()> {
        ensure!(self.soap(GET).await?.is_none(), "external port in use");
        if stop.is_cancelled() {
            return Ok(());
        }
        let result = async {
            loop {
                self.soap(ADD).await?;
                let entry = self.owned().await?.context("unconfirmed mapping")?;
                let ttl = entry.new_lease_duration;
                ensure!(
                    (20..=LEASE).contains(&ttl)
                        && matches!(entry.new_enabled.as_str(), "1" | "true"),
                    "invalid lease"
                );
                *status.write() = "mapped";
                tokio::select! {
                    _ = stop.cancelled() => return Ok(()),
                    _ = tokio::time::sleep(Duration::from_secs(u64::from(ttl / 2))) => {}
                }
                // Never replace a mapping taken over while we were asleep.
                let latest = self.owned().await?.context("expired lease")?;
                ensure!(latest.new_lease_duration >= 4, "lease about to expire");
                if stop.is_cancelled() {
                    return Ok(());
                }
            }
        }
        .await;
        // Even an Add timeout may have installed a mapping. Re-read before
        // deleting, and leave any foreign entry strictly alone.
        if self.owned().await?.is_some() {
            self.soap(DELETE).await?;
        }
        result
    }
}

pub(super) async fn run(
    port: u16,
    gateway: Option<Lookup>,
    stop: &CancellationToken,
    status: &RwLock<&'static str>,
) -> Result<()> {
    if stop.is_cancelled() {
        return Ok(());
    }
    let lookup = if cfg!(target_os = "android") {
        gateway.unwrap_or(gateway::system)
    } else {
        gateway::system
    };
    let route = Route::current(lookup).context("no suitable gateway")?;
    let (client, control) = tokio::select! {
        biased;
        _ = stop.cancelled() => return Ok(()),
        result = timeout(Duration::from_secs(5), discover(route, lookup)) => result??,
    };
    let lease = Lease {
        client,
        control,
        local: route.local,
        port,
        tag: format!("Togata-{:016x}", rand::random::<u64>()),
        same_network: || Route::current(lookup) == Some(route),
    };
    lease.maintain(stop, status).await
}

#[cfg(test)]
#[path = "inbound_tests.rs"]
mod tests;
