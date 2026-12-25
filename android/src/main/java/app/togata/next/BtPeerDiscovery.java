package app.togata.next;

import java.io.Closeable;
import java.io.IOException;
import java.net.InetAddress;
import java.net.Proxy;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Map;
import java.util.Queue;
import java.util.UUID;
import java.util.concurrent.ConcurrentLinkedQueue;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import okhttp3.Call;
import okhttp3.Callback;
import okhttp3.Dns;
import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.Response;
import org.libtorrent4j.Entry;
import org.libtorrent4j.TcpEndpoint;
import org.libtorrent4j.TorrentHandle;
import org.libtorrent4j.Vectors;
import org.libtorrent4j.swig.entry;

/**
 * 标题：Android BT 备用节点发现
 * 功能：UDP 查找停滞时用系统 HTTPS 查询一次，分片传输仍交给 libtorrent。
 * 作者：Togata contributors
 * 创建日期：2026-12-25 11:44:10
 */
final class BtPeerDiscovery implements Callback, Closeable {
    private static final String[] TRACKERS = {
        "https://t1.hloli.org/announce",
        "https://tracker.nekomi.cn/announce",
        "https://tracker.aburaya.live/announce"
    };
    private static final int MAX_REPLY = 16384;
    private static final int NUM_WANT = 40;
    private final List<Call> calls = new ArrayList<>();
    private final Queue<byte[]> replies = new ConcurrentLinkedQueue<>();
    private final AtomicInteger failed = new AtomicInteger();
    private int received;

    boolean started() { return !calls.isEmpty(); }
    boolean pending() { return received + failed.get() < calls.size(); }
    boolean unavailable() { return failed.get() == TRACKERS.length; }

    void start(Dns dns, String hash, int port, long left) {
        // Use Android's TLS trust store and the same VPN-aware DNS as the player.
        // The fixed tracker hosts must not redirect the selected info hash elsewhere.
        OkHttpClient client = new OkHttpClient.Builder()
            .dns(dns).proxy(Proxy.NO_PROXY)
            .followRedirects(false).followSslRedirects(false)
            .retryOnConnectionFailure(false).callTimeout(6, TimeUnit.SECONDS).build();
        String peer = "-TG3000-" + UUID.randomUUID().toString().replace("-", "").substring(0, 12);
        String query = "?info_hash=" + hash.replaceAll("..", "%$0") + "&peer_id=" + peer +
            "&port=" + port + "&downloaded=0&uploaded=0&left=" + Math.max(1, left) +
            "&compact=1&numwant=" + NUM_WANT + "&event=started";
        for (String tracker : TRACKERS) {
            Call call = client.newCall(new Request.Builder().url(tracker + query).build());
            calls.add(call);
            call.enqueue(this);
        }
    }

    @Override public void onFailure(Call call, IOException error) {
        if (!call.isCanceled()) failed.incrementAndGet();
    }

    @Override public void onResponse(Call call, Response response) {
        try (Response reply = response) {
            if (reply.isSuccessful()) {
                byte[] body = reply.peekBody(MAX_REPLY + 1).bytes();
                if (body.length > 0 && body.length <= MAX_REPLY && body[0] == 'd') {
                    replies.add(body);
                    return;
                }
            }
            failed.incrementAndGet();
        } catch (IOException error) {
            onFailure(call, error);
        }
    }

    // Only the BT worker touches native objects, including the bencode decoder.
    void connect(TorrentHandle handle) {
        for (byte[] data; (data = replies.poll()) != null;) {
            try {
                for (TcpEndpoint peer : peers(data)) handle.swig().connect_peer(peer.swig());
                received++;
            } catch (IOException invalidReply) {
                failed.incrementAndGet();
            }
        }
    }

    static List<TcpEndpoint> peers(byte[] data) throws IOException {
        Entry response;
        try {
            response = Entry.bdecode(data);
        } catch (IllegalArgumentException error) {
            throw new IOException("BT 节点列表格式异常", error);
        }
        if (response.swig().type() != entry.data_type.dictionary_t)
            throw new IOException("BT 节点列表格式异常");
        Map<String, Entry> values = response.dictionary();
        if (values.containsKey("failure reason") || !values.containsKey("peers") && !values.containsKey("peers6"))
            throw new IOException("BT 节点查询失败");
        List<TcpEndpoint> peers = new ArrayList<>();
        for (int width : new int[]{4, 16}) {
            Entry list = values.get(width == 4 ? "peers" : "peers6");
            if (list == null) continue;
            if (list.swig().type() != entry.data_type.string_t)
                throw new IOException("BT 节点列表格式不支持");
            byte[] compact = Vectors.byte_vector2bytes(list.swig().string_bytes());
            if (compact.length % (width + 2) != 0) throw new IOException("BT 节点地址不完整");
            for (int i = 0; i < compact.length && peers.size() < NUM_WANT; i += width + 2) {
                InetAddress address = InetAddress.getByAddress(Arrays.copyOfRange(compact, i, i + width));
                int port = (compact[i + width] & 255) << 8 | (compact[i + width + 1] & 255);
                if (port != 0 && MobileDns.publicIp(address))
                    peers.add(new TcpEndpoint(address.getHostAddress(), port));
            }
        }
        return peers;
    }

    @Override public void close() {
        for (Call call : calls) call.cancel();
    }
}
