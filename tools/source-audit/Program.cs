using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using Togata.Core;
using Togata.Providers;
using Togata.Streaming;

// Run from the repository root. No network access until explicitly requested.
Console.OutputEncoding = Encoding.UTF8;
if (args.Contains("--recent-hd"))
{
    await RecentHd.RunAsync(args);
    return;
}
if (!args.Contains("--live"))
{
    Console.WriteLine("SourceAudit --live [--catalog] [--headers | --animation | --features 1..80] [--middle] [--decode] [--sources path] [--only source,source]");
    Console.WriteLine("SourceAudit --recent-hd 1..80 [--skip n] [--title exact-title] [--live --only source[,source]]");
    return;
}
string? Option(string key)
{
    int i = Array.IndexOf(args, key);
    if (i < 0) return null;
    if (i+1 >= args.Length || args[i+1].StartsWith("--")) throw new ArgumentException($"Missing {key} argument");
    return args[i+1];
}
var names = Option("--only")?.Split(',', StringSplitOptions.RemoveEmptyEntries);
var file = Option("--sources") ?? "content/sources.json";
var sources = Imports.Rules(File.ReadAllText(file));
var index = SiteIndex.Load(Path.GetDirectoryName(Path.GetFullPath(file))!,sources);
using var http = Network.CreateClient();
var json = new JsonSerializerOptions { Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping };
var samples = new List<(string Name,int Year)> { ("小城之春",1948), ("马路天使",1937) };
if (args.Contains("--headers")) samples.Add(("星际穿越",2014));
if (args.Contains("--animation"))
    samples = [("哪吒之魔童闹海",2025),("长安三万里",2023),("浪浪山小妖怪",2025)];
if (Option("--features") is string limit)
{
    if (names is not { Length:1 } || !int.TryParse(limit,out var n) || n is <1 or >80)
        throw new ArgumentException("Select one station with --only and 1..80 recent features.");
    samples=CinemaIndex.ReadFeatures("content").Where(f=>f.Year>=2019 && f.DurationSeconds>=3600 &&
        CinemaIndex.InRegion(f.Region,"华语")).Take(n).Select(f=>(f.Title,f.Year)).ToList();
}

await Parallel.ForEachAsync(sources.Where(s => names == null || names.Contains(s.Name))
    .DistinctBy(s => new Uri(s.Url).Host).Take(16),
    new ParallelOptions { MaxDegreeOfParallelism = 3 }, async (s, token) =>
{
    var endpoint = new Uri(s.Url);
    if (endpoint.Scheme != "https" || endpoint.Query != "" || !Network.IsPublicHost(endpoint))
        throw new InvalidDataException("Audit only accepts public HTTPS endpoints without query parameters.");
    void Log(string test, object result) => Console.WriteLine(JsonSerializer.Serialize(new {
        utc=DateTime.UtcNow, name=s.Name, host=endpoint.Host, test, result
    }, json));
    var provider = new MacCmsProvider(http, s.Url);
    if (s.DirectoryOnly)
        Log("片源目录",new {count=index.Count(s)});
    else if (args.Contains("--catalog"))
    {
        try
        {
            var categories = await provider.CategoriesAsync(token);
            if (!categories.TryGetValue("剧情", out var type)) throw new InvalidDataException("No drama category.");
            var ids = new HashSet<string>();
            for (int pg=1; pg<=2; pg++)
            {
                await Task.Delay(850, token);
                var timer = Stopwatch.StartNew();
                var page = await provider.BrowseAsync(type,pg,token);
                var rows = page.Movies;
                Log("剧情片", new { type, pg, page.Total, ms=timer.ElapsedMilliseconds,
                    count=rows.Count, fresh=rows.Count(r => ids.Add(r.Id)),
                    posters=rows.Count(r => r.Poster.StartsWith("https://")),
                    httpsHls=rows.Count(r => r.Sources.Any(v => Hls(new Uri(v.Url)))),
                    digest=Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(
                        string.Join('|',rows.Select(r=>r.Title+r.Year)))))[..16] });
            }
        }
        catch (Exception e) { Log("剧情片", new { error=Reason(e) }); return; }
    }
    foreach (var (title,year) in samples)
    {
        await Task.Delay(900,token);
        var timer = Stopwatch.StartNew();
        var key = $"{title} {year}";
        try
        {
            var rows = await index.SearchAsync(http,s,title,year,token);
            var matching = rows.Where(f => f.Title == title && f.Year == year &&
                f.DurationSeconds is 0 or >= 1200).ToArray();
            var urls = matching.SelectMany(f => f.Sources).Select(r => new Uri(r.Url))
                .Where(Hls)
                .Distinct().ToArray();
            Log(key, new { searchMs=timer.ElapsedMilliseconds, matched=matching.Length, httpsHls=urls.Length });
            // One direct stream per title. Never download a movie or request keys.
            if (urls.Length == 0) continue;
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
            timeout.CancelAfter(TimeSpan.FromSeconds(9));
            var origin = new Togata.Streaming.Origin(http);
            var asset = await Manifest.CheckAsync(origin,urls[0].AbsoluteUri,1080,timeout.Token);
            if (asset.List.Duration < 1200 || asset.List.Parts.Length < 2)
                throw new InvalidDataException("Too short for a film.");
            var raw = asset.Prefix.Data;
            var size = Transport.Dimensions(raw);
            int Rate(int part,long length)
            {
                var starts=asset.List.Starts;
                double duration=(part+1<starts.Length?starts[part+1]:asset.List.Duration)-starts[part];
                return length>0 && length%188==0 && duration>=1 ? (int)(length*8/1000d/duration) : 0;
            }
            string? middle=null;
            int middleKbps=0;
            if (args.Contains("--middle") && size.HasValue)
            {
                int part=asset.List.SegmentAt(asset.List.Duration/2);
                try
                {
                    var mid=await origin.ProbeAsync(asset.List.Parts[part],timeout.Token);
                    middle=mid.Dimensions is { } dim ? $"{dim.Width}x{dim.Height}" : "unknown";
                    middleKbps=Rate(part,mid.Size);
                }
                catch(Exception e) { middle=Reason(e); }
            }
            Log(key, new { host=urls[0].Host, mediaDomains=asset.List.Parts.Select(u => u.Host).Distinct().Count(),
                firstKbps=Rate(0,asset.Prefix.Size),middle,middleKbps,
                cuts=asset.List.Lines.Count(line=>line == "#EXT-X-DISCONTINUITY"),
                segments=asset.List.Parts.Length, seconds=(int)Math.Round(asset.List.Duration),
                asset.Info.LatencyMs, bytes=raw.Length,
                sha256=Convert.ToHexString(SHA256.HashData(raw)),
                sps=size is null ? null : $"{size.Value.Item1}x{size.Value.Item2}" });
            if (args.Contains("--decode") && ((title,year) is ("小城之春",1948) or ("马路天使",1937)))
            {
                // Only these two classic films may read beyond the normal 64 KiB probe.
                if (asset.Prefix.Size is < 1 or > 4*1024*1024)
                    throw new InvalidDataException("No bounded first segment to decode.");
                using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
                deadline.CancelAfter(TimeSpan.FromSeconds(20));
                var ts = await origin.SegmentAsync(asset.List.Parts[0],asset.Prefix,deadline.Token,onTail:null);
                int frames = await Decode(ts,deadline.Token);
                Log(key, new { segmentBytes=ts.Length, frames });
            }
        }
        catch (Exception e) { Log(key, new { error=Reason(e) }); }
    }
});

static async Task<int> Decode(byte[] segment, CancellationToken token)
{
    // FFmpeg receives a verified MPEG-TS buffer, no URLs or remote playlists.
    var command = new ProcessStartInfo(Environment.GetEnvironmentVariable("FFMPEG") ?? "ffmpeg")
    {
        Arguments = "-nostdin -hide_banner -v error -xerror -protocol_whitelist pipe -f mpegts -threads 2 " +
                    "-i pipe:0 -map 0:v:0 -map 0:a:0 -nostats -progress pipe:1 -f null -",
        RedirectStandardInput = true, RedirectStandardOutput = true, CreateNoWindow = true, UseShellExecute = false
    };
    using var p = Process.Start(command) ?? throw new InvalidOperationException("Missing FFmpeg.");
    try
    {
        var output = p.StandardOutput.ReadToEndAsync(token);
        await p.StandardInput.BaseStream.WriteAsync(segment, token);
        p.StandardInput.Close();
        await p.WaitForExitAsync(token);
        var last = (await output).Split('\n').LastOrDefault(line => line.StartsWith("frame="));
        if (p.ExitCode != 0 || last is null || !int.TryParse(last.AsSpan(6),out int frames) || frames < 1)
            throw new InvalidDataException("First segment did not decode cleanly.");
        return frames;
    }
    finally { if (!p.HasExited) p.Kill(); }
}

static bool Hls(Uri u) => u.Scheme == "https" && u.AbsolutePath.EndsWith(".m3u8", StringComparison.OrdinalIgnoreCase);

static string Reason(Exception e) => e switch
{
    OperationCanceledException => "timeout",
    HttpRequestException h => h.StatusCode is null ? h.HttpRequestError.ToString() : $"HTTP {(int)h.StatusCode}",
    InvalidDataException => e.Message,
    _ => e.GetType().Name
};
