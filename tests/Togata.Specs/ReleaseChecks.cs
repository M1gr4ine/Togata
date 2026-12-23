
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Togata.Core;

static class ReleaseChecks
{
    private static readonly byte[] Zip = Encoding.UTF8.GetBytes("offline release fixture");
    private static readonly string Hash = Convert.ToHexString(SHA256.HashData(Zip)).ToLowerInvariant();
    private const string Base = "https://github.com/M1gr4ine/Togata/releases/download/v1.12.0/";
    private static string Sum => Hash + "  Togata-Windows-x64.zip\n";
    private static string Metadata(string tag="v1.12.0", bool draft=false, bool prerelease=false,
        string? zipUrl=null, string? digest=null, string? sum=null, long? size=null)
    {
        var a = new object[] {
            new { name="Togata-Windows-x64.zip", state="uploaded", size=size ?? Zip.LongLength,
                browser_download_url=zipUrl ?? Base+"Togata-Windows-x64.zip", digest },
            new { name="SHA256SUMS.txt", state="uploaded", size=Encoding.UTF8.GetByteCount(sum ?? Sum),
                browser_download_url=Base+"SHA256SUMS.txt", digest=(string?)null }
        };
        return JsonSerializer.Serialize(new {tag_name=tag,draft,prerelease,body="release notes",assets=a});
    }

    private sealed class Handler(Func<HttpRequestMessage, HttpResponseMessage> respond) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request,CancellationToken token)
        {
            token.ThrowIfCancellationRequested();
            return Task.FromResult(respond(request));
        }
    }

    private static Handler Mock(string? metadata=null,string? sum=null,byte[]? data=null,
        Func<HttpRequestMessage,HttpResponseMessage?>? alter=null) => new(req =>
    {
        if (alter?.Invoke(req) is { } intercepted) return intercepted;
        string path=req.RequestUri!.AbsolutePath;
        if(path.EndsWith("/latest")) return Text(metadata ?? Metadata(sum:sum));
        if(path.EndsWith("/SHA256SUMS.txt")) return Text(sum ?? Sum);
        if(path.EndsWith("/Togata-Windows-x64.zip")) return new HttpResponseMessage(HttpStatusCode.OK) {
            Content=new ByteArrayContent(data ?? Zip) };
        return new HttpResponseMessage(HttpStatusCode.NotFound);
    });
    private static HttpResponseMessage Text(string body) => new(HttpStatusCode.OK) {
        Content=new StringContent(body,Encoding.UTF8,"application/json") };

    public static async Task Run(Action<bool,string> check)
    {
        async Task<bool> Fails(Func<Task> action)
        {
            try { await action(); return false; }
            catch (InvalidDataException) { return true; }
        }
        string dir=Path.Combine("artifacts","release-client","checks-"+Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(dir);
        try
        {
            string file=Path.Combine(dir,"asset.zip");
            using var service=new TogataReleases(Mock());
            var release=await service.CheckAsync(new Version(1,11,1),default);
            check(release is {Size:>0, Notes:"release notes"} && release.Version==new Version(1,12,0) &&
                release.Sha256==Hash,"release checks official version and checksum");
            check(await service.CheckAsync(new Version(1,12,0),default)==null &&
                await service.CheckAsync(new Version(1,13,0),default)==null,"release rejects same version and downgrade");
            long progress=0;
            await service.DownloadAsync(release!,file,new InlineProgress(n=>progress=n),default);
            check(File.ReadAllBytes(file).SequenceEqual(Zip) && progress==Zip.LongLength,"release download verifies content and reports bytes");
            bool existing=false;
            try { await service.DownloadAsync(release!,file,new InlineProgress(_=>{}),default); }
            catch(IOException){existing=true;}
            check(existing && File.ReadAllBytes(file).SequenceEqual(Zip),"release never overwrites or deletes an existing file");
            File.Delete(file);
            var large=new byte[4*1024*1024];
            Random.Shared.NextBytes(large);
            var bigRelease=release! with {Size=large.LongLength,Sha256=Convert.ToHexString(SHA256.HashData(large))};
            var progressTimes=new List<(long Value,long Time)>();
            var watch=System.Diagnostics.Stopwatch.StartNew();
            using(var big=new TogataReleases(Mock(data:large)))
            {
                await big.DownloadAsync(bigRelease,file,new InlineProgress(n=>progressTimes.Add((n,watch.ElapsedMilliseconds))),default);
                check(progressTimes.Count>0 && progressTimes[^1].Value==large.LongLength &&
                    progressTimes.Zip(progressTimes.Skip(1)).SkipLast(1).All(pair=>pair.Second.Time-pair.First.Time>=95),
                    "release progress is throttled and reports final byte count");
            }
            File.Delete(file);
            using(var broken=new TogataReleases(Mock(data:Encoding.UTF8.GetBytes(new string('x',Zip.Length)))))
            {
                check(await Fails(()=>broken.DownloadAsync(release!,file,new InlineProgress(_=>{}),default)) && !File.Exists(file),
                    "release removes a downloaded file with a wrong hash");
            }
            using(var broken=new TogataReleases(Mock(data:[1,2,3])))
            {
                check(await Fails(()=>broken.DownloadAsync(release!,file,new InlineProgress(_=>{}),default)) && !File.Exists(file),
                    "release rejects wrong content length");
            }
            using(var cts=new CancellationTokenSource())
            using(var cancelled=new TogataReleases(Mock()))
            {
                cts.Cancel();
                bool stopped=false;
                try { await cancelled.DownloadAsync(release!,file,new InlineProgress(_=>{}),cts.Token); }
                catch(OperationCanceledException){stopped=true;}
                check(stopped && !File.Exists(file),"release cancellation leaves no partial file");
            }
            using(var cts=new CancellationTokenSource())
            using(var cancelled=new TogataReleases(Mock()))
            {
                bool stopped=false;
                try { await cancelled.DownloadAsync(release!,file,new InlineProgress(_=>cts.Cancel()),cts.Token); }
                catch(OperationCanceledException){stopped=true;}
                check(stopped && !File.Exists(file),"release cancellation during download removes partial file");
            }
            using(var preview=new TogataReleases(Mock(metadata:Metadata(prerelease:true))))
                check(await preview.CheckAsync(new Version(1,0,0),default)==null,"release ignores previews");
            using(var draft=new TogataReleases(Mock(metadata:Metadata(draft:true))))
                check(await draft.CheckAsync(new Version(1,0,0),default)==null,"release ignores drafts");
            using(var invalid=new TogataReleases(Mock(metadata:Metadata(tag:"v1.12.0-beta"))))
                check(await Fails(async()=>{await invalid.CheckAsync(new Version(1,0,0),default);}),"release rejects nonstable tag");
            using(var invalid=new TogataReleases(Mock(metadata:Metadata(zipUrl:"https://evil.example/asset.zip"))))
                check(await Fails(async()=>{await invalid.CheckAsync(new Version(1,0,0),default);}),"release rejects external asset URL");
            using(var invalid=new TogataReleases(Mock(metadata:Metadata(digest:"sha256:"+new string('0',64)))))
                check(await Fails(async()=>{await invalid.CheckAsync(new Version(1,0,0),default);}),"release rejects metadata digest disagreement");
            var duplicate=Sum+Sum;
            using(var invalid=new TogataReleases(Mock(sum:duplicate)))
                check(await Fails(async()=>{await invalid.CheckAsync(new Version(1,0,0),default);}),"release rejects duplicate checksum");
            using(var invalid=new TogataReleases(Mock(metadata:Metadata(size:2L*1024*1024*1024+1))))
                check(await Fails(async()=>{await invalid.CheckAsync(new Version(1,0,0),default);}),"release rejects oversized archive");
            using(var invalid=new TogataReleases(Mock(alter:req => {
                if(!req.RequestUri!.AbsolutePath.EndsWith("/SHA256SUMS.txt"))return null;
                var response=new HttpResponseMessage(HttpStatusCode.Redirect);
                response.Headers.Location=new Uri("https://evil.example/data"); return response;
            })))
                check(await Fails(async()=>{await invalid.CheckAsync(new Version(1,0,0),default);}),"release blocks untrusted redirects");
            using(var redirected=new TogataReleases(Mock(alter:req => {
                if(req.RequestUri!.Host=="release-assets.githubusercontent.com")return Text(Sum);
                if(!req.RequestUri.AbsolutePath.EndsWith("/SHA256SUMS.txt"))return null;
                var response=new HttpResponseMessage(HttpStatusCode.Redirect);
                response.Headers.Location=new Uri("https://release-assets.githubusercontent.com/asset"); return response;
            })))
                check(await redirected.CheckAsync(new Version(1,0,0),default)!=null,"release accepts trusted GitHub redirect");
        }
        finally { Directory.Delete(dir,true); }
    }
    private sealed class InlineProgress(Action<long> report) : IProgress<long>
    {
        public void Report(long value)=>report(value);
    }
}
