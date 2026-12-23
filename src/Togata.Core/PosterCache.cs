using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;

namespace Togata.Core;

public sealed record PosterFrame<T>(T Value, int NativeWidth, long PixelBytes) where T : class;

// One flight per source. The decoder sees the largest width requested while the bytes were in transit.
public sealed class PosterCache<T> where T : class
{
    public const int DiskLimitMiB = 96;
    private const int Workers = 5, Pending = 64, PriorityWidth = 900;
    private readonly object _gate = new();
    private readonly Dictionary<string, Flight> _flights = new(StringComparer.Ordinal);
    private readonly Dictionary<string, Entry> _frames = new(StringComparer.Ordinal);
    private readonly HttpClient _http;
    private readonly PosterFiles _files;
    private readonly Func<byte[], int, PosterFrame<T>?> _decode;
    private readonly Func<string, CancellationToken, Task<byte[]?>> _readLocal;
    private readonly Action<string> _log;
    private readonly long _budget;
    private readonly TimeProvider _clock;
    private long _bytes, _order;
    private int _active;
    private CancellationTokenSource _lifetime = new();

    private sealed class Flight(string path, int width, CancellationToken token)
    {
        internal readonly string Path = path;
        internal int Width = width;
        internal readonly CancellationToken Token = token;
        internal bool Running;
        internal long Order;
        internal bool Priority => Width >= PriorityWidth;
        internal readonly TaskCompletionSource<T?> Done = new(TaskCreationOptions.RunContinuationsAsynchronously);
    }

    private sealed record Entry(byte[] Bytes, T Value, int Width, long Size, long Expires)
    {
        internal long Order;
    }

    public PosterCache(HttpClient http, string dataFolder, IEnumerable<string> featuredUrls,
        Func<byte[], int, PosterFrame<T>?> decode, Func<string, CancellationToken, Task<byte[]?>> readLocal,
        Action<string> log, long diskLimit = DiskLimitMiB * 1024L * 1024, long memoryLimit = 88L * 1024 * 1024,
        TimeProvider? clock = null, SiteIndex? bundledIndex = null)
    {
        _http = http;
        _clock = clock ?? TimeProvider.System;
        _files = new PosterFiles(dataFolder, featuredUrls, bundledIndex, diskLimit, _clock, log);
        _decode = decode;
        _readLocal = readLocal;
        _log = log;
        _budget = memoryLimit;
    }

    public Task<T?> Get(string path, int width)
    {
        if (string.IsNullOrEmpty(path) || width <= 0) return Task.FromResult<T?>(null);
        lock (_gate)
        {
            if (_frames.TryGetValue(path, out var cached) && cached.Expires > _clock.GetUtcNow().UtcTicks)
            {
                cached.Order = ++_order;
                _files.Touch(path);
                if (cached.Width >= width) return Task.FromResult<T?>(cached.Value);
            }
            if (_flights.TryGetValue(path, out var job))
            {
                job.Width = Math.Max(width, job.Width);
                job.Order = ++_order;
            }
            else
            {
                if (_flights.Count >= Pending && _flights.Values.Count(j => !j.Running) >= Pending)
                {
                    var stale = _flights.Values.Where(j => !j.Running && (width >= PriorityWidth || !j.Priority))
                        .MinBy(j => (j.Priority, j.Order));
                    if (stale == null) return Task.FromResult<T?>(null);
                    _flights.Remove(stale.Path);
                    stale.Done.TrySetResult(null);
                }
                job = new Flight(path, width, _lifetime.Token) { Order = ++_order };
                _flights.Add(path, job);
            }
            Pump();
            return job.Done.Task;
        }
    }

    // Leave one slot available for the hero image, player or details even when many cards are slow.
    private void Pump()
    {
        while (_active < Workers)
        {
            var next = _flights.Values.Where(j => !j.Running).MaxBy(j => (j.Priority, j.Order));
            if (next == null || !next.Priority && _active == Workers - 1) break;
            next.Running = true;
            _active++;
            _ = Task.Run(() => RunAsync(next));
        }
    }

    private async Task RunAsync(Flight job)
    {
        var path = job.Path;
        try
        {
            Entry? cached;
            lock (_gate)
            {
                if (!Current(job)) return;
                _frames.TryGetValue(path, out cached);
            }
            var expires = _clock.GetUtcNow().AddMinutes(15).UtcTicks;
            if (cached != null && cached.Expires > _clock.GetUtcNow().UtcTicks)
            {
                if (Publish(job, cached.Bytes, cached.Expires, false)) return;
                lock (_gate) if (Current(job)) Forget(path);
            }

            if (!Links.IsPublicWeb(path))
            {
                var local = await _readLocal(path, job.Token).ConfigureAwait(false);
                if (local != null) Publish(job, local, long.MaxValue, false);
                return;
            }
            bool allowed = _files.Allows(path);
            if (allowed && _files.Read(path) is { } disk)
            {
                if (Publish(job, disk.Bytes, disk.Expires, false)) return;
                _files.Remove(path);
            }

            lock (_gate) if (!Current(job)) return;
            using var limit = CancellationTokenSource.CreateLinkedTokenSource(job.Token);
            limit.CancelAfter(TimeSpan.FromSeconds(8));
            using var response = await Network.OpenAsync(_http, new Uri(path), limit.Token).ConfigureAwait(false);
            var bytes = await Network.ReadLimitedAsync(response.Content, PosterFiles.MaxFile, limit.Token).ConfigureAwait(false);
            var policy = response.Headers.CacheControl;
            var now = _clock.GetUtcNow();
            if (allowed) expires = now.AddDays(7).UtcTicks;
            if (policy?.MaxAge is { } age)
                expires = Math.Min(expires, now.UtcTicks + Math.Clamp(age.Ticks - (response.Headers.Age?.Ticks ?? 0), 0, TimeSpan.TicksPerDay * 7));
            if (response.Content.Headers.Expires is { } until) expires = Math.Min(expires, until.UtcTicks);
            if (policy?.NoStore == true || policy?.NoCache == true) expires = 0;
            bool persist = allowed && policy?.Private != true && response.RequestMessage?.RequestUri?.OriginalString == path;
            Publish(job, bytes, expires, persist);
        }
        catch (OperationCanceledException) { }
        catch (Exception e) { _log("artwork " + e.GetType().Name); }
        finally
        {
            lock (_gate)
            {
                if (Current(job)) _flights.Remove(path);
                _active--;
                job.Done.TrySetResult(null);
                Pump();
            }
        }
    }

    private bool Current(Flight job) => _flights.TryGetValue(job.Path, out var current) && current == job;

    private bool Publish(Flight job, byte[] bytes, long expires, bool persist)
    {
        while (true)
        {
            int width;
            lock (_gate)
            {
                if (!Current(job)) return true;
                width = job.Width;
            }
            PosterFrame<T>? frame;
            try { frame = _decode(bytes, width); }
            catch (Exception e)
            {
                _log("poster decode " + e.GetType().Name);
                return false;
            }
            if (frame == null) return false;
            if (persist && expires > _clock.GetUtcNow().UtcTicks)
            {
                _files.Write(job.Path, bytes, expires, job.Token);
                persist = false;
            }
            var covering = width >= frame.NativeWidth ? int.MaxValue : width;
            lock (_gate)
            {
                if (!Current(job)) return true;
                if (covering < job.Width) continue;
                var size = frame.PixelBytes + bytes.LongLength;
                if (expires > _clock.GetUtcNow().UtcTicks && size <= _budget)
                {
                    Forget(job.Path);
                    while (_frames.Count >= 256 || _bytes + size > _budget)
                        Forget(_frames.MinBy(pair => pair.Value.Order).Key);
                    _frames[job.Path] = new Entry(bytes, frame.Value, covering, size, expires) { Order = ++_order };
                    _bytes += size;
                }
                _flights.Remove(job.Path);
                job.Done.TrySetResult(frame.Value);
            }
            return true;
        }
    }

    private void Forget(string path)
    {
        if (_frames.Remove(path, out var entry)) _bytes -= entry.Size;
    }

    // A source switch invalidates both waiting and running requests. Keep already
    // cached images so reopening the same shelf does not require another download.
    public void CancelPending() => Invalidate(false);

    public Task<bool> ClearAsync()
    {
        Invalidate(true);
        return Task.Run(_files.Clear);
    }

    private void Invalidate(bool clearFrames)
    {
        CancellationTokenSource old;
        lock (_gate)
        {
            old = _lifetime;
            _lifetime = new CancellationTokenSource();
            foreach (var job in _flights.Values) job.Done.TrySetResult(null);
            _flights.Clear();
            if (clearFrames)
            {
                _frames.Clear();
                _bytes = 0;
            }
        }
        old.Cancel();
        old.Dispose();
    }
}

// All file access runs on the worker threads. Memory hits can update recency without waiting on file I/O.
internal sealed class PosterFiles(string root, IEnumerable<string> featured, SiteIndex? bundledIndex, long limit, TimeProvider clock, Action<string> log)
{
    internal const int MaxFile = 6 * 1024 * 1024;
    private const int Header = 8 + 32;
    private readonly string _folder = Path.Combine(root, "posters-v1");
    private readonly object _io = new();
    private readonly Lazy<HashSet<string>> _allowed = new(() => Allowlist(featured,bundledIndex));
    private readonly Dictionary<string, Item> _index = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, Item> _hot = new(StringComparer.Ordinal);
    private bool _loaded;
    private long _size, _next;
    private sealed class Item(string file, long size)
    {
        internal readonly string FileName = file;
        internal readonly long Size = size;
        internal long Order;
    }

    private static HashSet<string> Allowlist(IEnumerable<string> urls, SiteIndex? bundledIndex)
    {
        var allowed = new HashSet<string>(StringComparer.Ordinal);
        foreach (string url in urls)
        {
            if (url.Length > 100 || !Regex.IsMatch(url, @"\Ahttps://image\.tmdb\.org/t/p/(?:w342|w1280)/[a-zA-Z0-9]{1,40}\.jpg\z")) continue;
            allowed.Add(url);
            if (url.Contains("/w1280/", StringComparison.Ordinal))
                allowed.Add(url.Replace("/w1280/", "/w300/", StringComparison.Ordinal));
        }
        if(bundledIndex!=null)allowed.UnionWith(bundledIndex.ApprovedPosters());
        return allowed;
    }

    internal bool Allows(string url) => limit > Header && (BtPosters.IsServicePoster(url) || _allowed.Value.Contains(url));
    private static string Key(string url) => Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(url))) + ".poster";
    private static bool FileError(Exception e) => e is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException;

    internal void Touch(string url)
    {
        if (_hot.TryGetValue(url, out var item))
            Interlocked.Exchange(ref item.Order, Interlocked.Increment(ref _next));
    }

    private void Initialize()
    {
        if (_loaded) return;
        _index.Clear();
        _hot.Clear();
        _size = 0;
        var folder = Directory.CreateDirectory(_folder);
        if (folder.Attributes.HasFlag(FileAttributes.ReparsePoint)) throw new IOException("封面目录不能是链接。");
        // Last write is the download date. Accesses change eviction order, never the hard age limit.
        foreach (var file in folder.EnumerateFiles().OrderBy(f => f.LastAccessTimeUtc))
        {
            if (file.Attributes.HasFlag(FileAttributes.ReparsePoint)) continue;
            if (Regex.IsMatch(file.Name, @"\A[0-9a-f]{32}\.part\z")) { file.Delete(); continue; }
            if (!Regex.IsMatch(file.Name, @"\A[A-F0-9]{64}\.poster\z")) continue;
            if (file.Length is <= Header or > Header + MaxFile ||
                file.LastWriteTimeUtc <= clock.GetUtcNow().UtcDateTime.AddDays(-7)) { file.Delete(); continue; }
            _index[file.Name] = new Item(file.FullName, file.Length) { Order = Interlocked.Increment(ref _next) };
            _size += file.Length;
        }
        MakeRoom(0);
        _loaded = true;
    }

    private void Evict(string key)
    {
        if (!_index.TryGetValue(key, out var entry)) return;
        File.Delete(entry.FileName);
        _index.Remove(key);
        _size -= entry.Size;
    }

    private void MakeRoom(long incoming)
    {
        while (_index.Count > 0 && _size + incoming > limit)
            Evict(_index.MinBy(x => Volatile.Read(ref x.Value.Order)).Key);
    }

    // Bind the checksum to the requested URL so swapped cache files cannot show the wrong film.
    private static byte[] Checksum(string url, byte[] bytes) =>
        HMACSHA256.HashData(Encoding.UTF8.GetBytes(url), bytes);

    internal (byte[] Bytes, long Expires)? Read(string url)
    {
        lock (_io)
        {
            try
            {
                Initialize();
                var key = Key(url);
                if (!_index.TryGetValue(key, out var item)) return null;
                using (var input = File.OpenRead(item.FileName))
                {
                    if (input.Length == item.Size)
                    {
                        Span<byte> header = stackalloc byte[Header];
                        input.ReadExactly(header);
                        long expires = BinaryPrimitives.ReadInt64LittleEndian(header);
                        var now = clock.GetUtcNow();
                        if (expires > now.UtcTicks && expires <= now.AddDays(7).UtcTicks)
                        {
                            byte[] bytes = new byte[checked((int)item.Size - Header)];
                            input.ReadExactly(bytes);
                            if (header[8..].SequenceEqual(Checksum(url, bytes)))
                            {
                                input.Dispose();
                                _hot[url] = item;
                                Touch(url);
                                File.SetLastAccessTimeUtc(item.FileName, now.UtcDateTime);
                                return (bytes, expires);
                            }
                        }
                    }
                }
                Evict(key);
            }
            catch (Exception e) when (FileError(e)) { log("poster read " + e.GetType().Name); }
            return null;
        }
    }

    internal void Remove(string url)
    {
        lock (_io)
        {
            try { Evict(Key(url)); }
            catch (Exception e) when (FileError(e)) { log("poster remove " + e.GetType().Name); }
        }
    }

    internal void Write(string url, byte[] bytes, long expires, CancellationToken token)
    {
        if (bytes.Length + Header > limit || !Allows(url)) return;
        lock (_io)
        {
            if (token.IsCancellationRequested) return;
            try
            {
                Initialize();
                string key = Key(url);
                string target = Path.Combine(_folder, key);
                string temp = Path.Combine(_folder, Guid.NewGuid().ToString("N") + ".part");
                Evict(key);
                MakeRoom(bytes.Length + Header);
                try
                {
                    using (var output = new FileStream(temp, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                    {
                        Span<byte> header = stackalloc byte[Header];
                        BinaryPrimitives.WriteInt64LittleEndian(header, expires);
                        Checksum(url, bytes).CopyTo(header[8..]);
                        output.Write(header);
                        output.Write(bytes);
                    }
                    if (token.IsCancellationRequested) return;
                    var now = clock.GetUtcNow().UtcDateTime;
                    File.SetLastWriteTimeUtc(temp, now);
                    File.SetLastAccessTimeUtc(temp, now);
                    File.Move(temp, target, true);
                    var item = new Item(target, bytes.Length + Header) { Order = Interlocked.Increment(ref _next) };
                    _size += item.Size;
                    _hot[url] = item;
                    _index[key] = item;
                }
                finally { if (File.Exists(temp)) File.Delete(temp); }
            }
            catch (Exception e) when (FileError(e)) { log("poster write " + e.GetType().Name); }
        }
    }

    internal bool Clear()
    {
        lock (_io)
        {
            _loaded = false;
            try
            {
                if (!Directory.Exists(_folder)) return true;
                Initialize();
                foreach (var key in _index.Keys.ToArray()) Evict(key);
                return true;
            }
            catch (Exception e) when (FileError(e)) { log("poster clear " + e.GetType().Name); return false; }
            finally { _hot.Clear(); }
        }
    }
}
