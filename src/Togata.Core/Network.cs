using System.Net;
using System.Net.Sockets;

namespace Togata.Core;

public static class Network
{
    public static bool IsPublicHost(Uri u)
    {
        if (u.Scheme is not ("http" or "https") || u.IsLoopback || u.UserInfo.Length > 0 ||
            !u.IsDefaultPort || u.HostNameType == UriHostNameType.Unknown || u.Fragment.Length > 0) return false;
        string host = u.IdnHost.TrimEnd('.');
        if (IPAddress.TryParse(host, out var ip)) return IsPublicAddress(ip);
        return host.Contains('.') && !new[] { ".local", ".localhost", ".internal", ".home", ".lan", ".arpa" }
            .Any(s => host.EndsWith(s, StringComparison.OrdinalIgnoreCase));
    }

    public static bool IsPublicAddress(IPAddress ip)
    {
        if (ip.IsIPv4MappedToIPv6) return IsPublicAddress(ip.MapToIPv4());
        if (IPAddress.IsLoopback(ip)) return false;
        byte[] b = ip.GetAddressBytes();
        if (b.Length == 16)
            return (b[0] & 0xe0) == 0x20 && !(b[0] == 0x20 && b[1] == 1 && (b[2] == 0 && b[3] == 2 || b[2] == 13 && b[3] == 184));
        return b[0] is > 0 and < 224 and not 10 and not 127 &&
            !(b[0] == 169 && b[1] == 254 || b[0] == 172 && b[1] is >= 16 and <= 31 ||
              b[0] == 192 && b[1] is 0 or 168 || b[0] == 100 && b[1] is >= 64 and <= 127 ||
              b[0] == 198 && b[1] is 18 or 19);
    }

    // Keep the system's proxy (including local desktop proxy applications). Only allow an
    // exception for a socket to that proxy itself, never for a URI supplied by a catalogue.
    private static async ValueTask<Stream> Connect(SocketsHttpConnectionContext ctx, CancellationToken token)
    {
        var end = ctx.DnsEndPoint;
        var uri = ctx.InitialRequestMessage.RequestUri!;
        // SocketsHttpHandler creates CONNECT internally for HTTPS tunnels. Its URI is
        // the proxy itself. The outer guard admits GET and HEAD only.
        bool isProxy = ctx.InitialRequestMessage.Method == HttpMethod.Connect;
        if (!isProxy && (!string.Equals(end.Host, uri.IdnHost, StringComparison.OrdinalIgnoreCase) || end.Port != uri.Port))
        {
            var proxy = HttpClient.DefaultProxy.GetProxy(uri);
            isProxy = proxy is not null && proxy.IdnHost.Equals(end.Host, StringComparison.OrdinalIgnoreCase)
                && proxy.Port == end.Port;
        }
        var addresses = await Dns.GetHostAddressesAsync(end.Host, token).ConfigureAwait(false);
        var usable = addresses.Where(ip => isProxy || IsPublicAddress(ip)).ToArray();
        if (usable.Length == 0) throw new HttpRequestException("无法连接该地址。");
        var socket = new Socket(SocketType.Stream, ProtocolType.Tcp) { NoDelay = true };
        try
        {
            await socket.ConnectAsync(usable, end.Port, token).ConfigureAwait(false);
            return new NetworkStream(socket, ownsSocket: true);
        }
        catch
        {
            socket.Dispose();
            throw;
        }
    }

    internal sealed class Guard(HttpMessageHandler inner) : DelegatingHandler(inner)
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            if ((request.Method != HttpMethod.Get && request.Method != HttpMethod.Head)
                || request.RequestUri is null || !IsPublicHost(request.RequestUri))
                throw new HttpRequestException("在线片源不允许访问本机、私网或非标准端口。");
            // Negotiate multiplexing for shared HTTPS origins, retaining the
            // existing HTTP/1.1 path for older providers and system proxies.
            if(request.RequestUri.Scheme=="https" && request.Version==HttpVersion.Version11 &&
                request.VersionPolicy==HttpVersionPolicy.RequestVersionOrLower)
                request.Version=HttpVersion.Version20;
            return base.SendAsync(request, cancellationToken);
        }
    }

    private static SocketsHttpHandler Transport(NetworkRoutes? direct=null) => new()
    {
        UseProxy = direct==null,
        UseCookies = false, AllowAutoRedirect = false, ConnectTimeout = TimeSpan.FromSeconds(6),
        PooledConnectionLifetime = TimeSpan.FromMinutes(10), PooledConnectionIdleTimeout = TimeSpan.FromMinutes(5),
        MaxConnectionsPerServer = 8, AutomaticDecompression = DecompressionMethods.All,
        ConnectCallback = direct==null ? Connect : direct.ConnectDirect, MaxResponseHeadersLength = 48
    };

    public static HttpClient CreateClient(NetworkRoutes? routes=null)
    {
        HttpMessageHandler handler=Transport();
        if(routes!=null)handler=new NetworkRoutes.Handler(routes,handler,Transport(routes));
        var client = new HttpClient(new Guard(handler)) { Timeout = TimeSpan.FromSeconds(20) };
        client.DefaultRequestHeaders.UserAgent.ParseAdd("Togata/1.0");
        return client;
    }

    public static async Task<HttpResponseMessage> OpenAsync(HttpClient http, Uri uri, CancellationToken token, long? lastByte = null)
    {
        for (int i = 0; i < 5; i++)
        {
            if (!IsPublicHost(uri)) throw new InvalidDataException("非公开资源地址。");
            using var request = new HttpRequestMessage(HttpMethod.Get, uri);
            if (lastByte.HasValue) request.Headers.Range = new(0, lastByte);
            var response = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, token).ConfigureAwait(false);
            if ((int)response.StatusCode is >= 300 and < 400 && response.Headers.Location is { } next)
            {
                response.Dispose();
                var redirected = new Uri(uri, next);
                if (uri.Scheme == "https" && redirected.Scheme != uri.Scheme) throw new InvalidDataException("不安全的跳转。");
                uri = redirected;
                continue;
            }
            try { return response.EnsureSuccessStatusCode(); }
            catch { response.Dispose(); throw; }
        }
        throw new HttpRequestException("资源跳转次数过多。");
    }

    public static async Task<byte[]> ReadLimitedAsync(HttpContent content, int limit, CancellationToken token)
    {
        if (content.Headers.ContentLength > limit) throw new InvalidDataException("文件超出允许的大小。");
        using var dst = new MemoryStream();
        await using var stream = await content.ReadAsStreamAsync(token).ConfigureAwait(false);
        var buffer = new byte[16384];
        int length;
        while ((length = await stream.ReadAsync(buffer, token).ConfigureAwait(false)) != 0)
        {
            if (dst.Length + length > limit) throw new InvalidDataException("文件超出允许的大小。");
            dst.Write(buffer, 0, length);
        }
        return dst.ToArray();
    }
}
