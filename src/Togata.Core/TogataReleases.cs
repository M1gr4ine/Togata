using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Togata.Core;

public sealed record TogataRelease(Version Version, string Notes, long Size, Uri DownloadUrl, string Sha256);

/// <summary>Checks the official stable release only when requested by the caller.</summary>
public sealed class TogataReleases : IDisposable
{
    private const string Repo = "M1gr4ine/Togata";
    private const string ZipName = "Togata-Windows-x64.zip";
    private const string SumName = "SHA256SUMS.txt";
    private const long MaxZip = 2L * 1024 * 1024 * 1024;
    private static readonly Uri Latest = new("https://api.github.com/repos/" + Repo + "/releases/latest");
    private readonly HttpClient _client;

    public TogataReleases() : this(new SocketsHttpHandler { AllowAutoRedirect = false }) { }
    // A supplied handler must also disable automatic redirects.
    public TogataReleases(HttpMessageHandler handler)
    {
        _client = new HttpClient(handler) { Timeout = Timeout.InfiniteTimeSpan };
        _client.DefaultRequestHeaders.UserAgent.ParseAdd("Togata-Updater/1.0");
        _client.DefaultRequestHeaders.Accept.ParseAdd("application/vnd.github+json");
    }

    public async Task<TogataRelease?> CheckAsync(Version current, CancellationToken token)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
        timeout.CancelAfter(TimeSpan.FromSeconds(30));
        using var response = await OpenAsync(Latest, true, timeout.Token).ConfigureAwait(false);
        var json = await ReadLimitedAsync(response, 1024 * 1024, timeout.Token).ConfigureAwait(false);
        using var document = JsonDocument.Parse(json);
        var root = document.RootElement;
        if (root.GetProperty("draft").GetBoolean() || root.GetProperty("prerelease").GetBoolean()) return null;
        var tag = root.GetProperty("tag_name").GetString() ?? "";
        if (!Regex.IsMatch(tag, @"^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$", RegexOptions.CultureInvariant) ||
            !Version.TryParse(tag[1..], out var version))
            throw new InvalidDataException("Invalid release version.");
        if (version.CompareTo(current) <= 0) return null;
        var assets = root.GetProperty("assets").EnumerateArray().ToArray();
        JsonElement Asset(string name)
        {
            var matches = assets.Where(a => a.GetProperty("name").GetString() == name).ToArray();
            if (matches.Length != 1 || matches[0].GetProperty("state").GetString() != "uploaded")
                throw new InvalidDataException("Release assets are missing or ambiguous.");
            return matches[0];
        }
        var zip = Asset(ZipName);
        var sums = Asset(SumName);
        long size = zip.GetProperty("size").GetInt64();
        long sumsSize = sums.GetProperty("size").GetInt64();
        if (size <= 0 || size > MaxZip || sumsSize <= 0 || sumsSize > 65536)
            throw new InvalidDataException("Release asset size is invalid.");
        Uri AssetUri(JsonElement item, string name)
        {
            var value = item.GetProperty("browser_download_url").GetString();
            string expected = "https://github.com/" + Repo + "/releases/download/" + tag + "/" + name;
            if (!string.Equals(value, expected, StringComparison.Ordinal))
                throw new InvalidDataException("Release asset URL does not match its version.");
            return new Uri(expected);
        }
        Uri download = AssetUri(zip, ZipName);
        Uri checksum = AssetUri(sums, SumName);
        using var sumResponse = await OpenAsync(checksum, false, timeout.Token).ConfigureAwait(false);
        var sumBytes = await ReadLimitedAsync(sumResponse, 65536, timeout.Token).ConfigureAwait(false);
        if (sumBytes.LongLength != sumsSize) throw new InvalidDataException("Checksum file size does not match release metadata.");
        string text = new UTF8Encoding(false, true).GetString(sumBytes);
        var lines = text.Split('\n').Select(line => line.TrimEnd('\r')).Where(line => line.Length != 0).ToArray();
        if (lines.Any(line => !Regex.IsMatch(line, @"^[0-9a-fA-F]{64}  [^\r\n]+$", RegexOptions.CultureInvariant)))
            throw new InvalidDataException("Invalid checksum file.");
        var matching = lines.Where(line => line[66..] == ZipName).ToArray();
        if (matching.Length != 1) throw new InvalidDataException("Windows checksum is missing or ambiguous.");
        string hash = matching[0][..64].ToLowerInvariant();
        if (zip.TryGetProperty("digest", out var digest) && digest.ValueKind != JsonValueKind.Null)
        {
            var advertised = digest.GetString();
            if (!string.Equals(advertised, "sha256:" + hash, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("Release checksums disagree.");
        }
        string notes = root.TryGetProperty("body", out var body) && body.ValueKind == JsonValueKind.String
            ? body.GetString() ?? "" : "";
        return new TogataRelease(version, notes, size, download, hash);
    }

    public async Task DownloadAsync(TogataRelease release, string file, IProgress<long> bytes, CancellationToken token)
    {
        ArgumentNullException.ThrowIfNull(release);
        ArgumentNullException.ThrowIfNull(bytes);
        if (release.Version.Build < 0 || release.Version.Revision >= 0 || release.Size <= 0 || release.Size > MaxZip ||
            !Regex.IsMatch(release.Sha256, @"^[0-9a-fA-F]{64}$", RegexOptions.CultureInvariant) ||
            release.DownloadUrl.AbsoluteUri != "https://github.com/" + Repo + "/releases/download/v" + release.Version + "/" + ZipName)
            throw new InvalidDataException("Invalid Windows release.");
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(token);
        timeout.CancelAfter(TimeSpan.FromMinutes(30));
        bool created = false;
        try
        {
            using var response = await OpenAsync(release.DownloadUrl, false, timeout.Token).ConfigureAwait(false);
            if (response.Content.Headers.ContentLength is long length && length != release.Size)
                throw new InvalidDataException("Download size does not match release metadata.");
            await using var input = await response.Content.ReadAsStreamAsync(timeout.Token).ConfigureAwait(false);
            await using var output = new FileStream(file, FileMode.CreateNew, FileAccess.Write, FileShare.None, 65536, FileOptions.Asynchronous);
            created = true;
            using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            byte[] buffer = new byte[65536];
            long total = 0, reported = 0, lastReport = -100;
            var clock = Stopwatch.StartNew();
            int count;
            while ((count = await input.ReadAsync(buffer, timeout.Token).ConfigureAwait(false)) != 0)
            {
                total += count;
                if (total > release.Size) throw new InvalidDataException("Download exceeds expected size.");
                hash.AppendData(buffer, 0, count);
                await output.WriteAsync(buffer.AsMemory(0, count), timeout.Token).ConfigureAwait(false);
                if (clock.ElapsedMilliseconds - lastReport >= 100)
                {
                    bytes.Report(total);
                    reported = total;
                    lastReport = clock.ElapsedMilliseconds;
                }
            }
            if (total != release.Size || !CryptographicOperations.FixedTimeEquals(hash.GetHashAndReset(), Convert.FromHexString(release.Sha256)))
                throw new InvalidDataException("Download checksum or size does not match the official release.");
            await output.FlushAsync(timeout.Token).ConfigureAwait(false);
            if (reported != total) bytes.Report(total);
        }
        catch
        {
            if (created) try { File.Delete(file); } catch (IOException) { } catch (UnauthorizedAccessException) { }
            throw;
        }
    }

    private async Task<HttpResponseMessage> OpenAsync(Uri first, bool api, CancellationToken token)
    {
        var uri = first;
        for (int i = 0; i <= 5; i++)
        {
            if (!Trusted(uri, api && i == 0)) throw new InvalidDataException("Untrusted release download location.");
            using var request = new HttpRequestMessage(HttpMethod.Get, uri);
            var response = await _client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, token).ConfigureAwait(false);
            Uri? effective = response.RequestMessage?.RequestUri;
            if (effective != null && !Trusted(effective, api && i == 0)) { response.Dispose(); throw new InvalidDataException("Untrusted release download location."); }
            if ((int)response.StatusCode is 301 or 302 or 303 or 307 or 308)
            {
                var location = response.Headers.Location;
                response.Dispose();
                if (location == null) throw new InvalidDataException("Release redirect has no destination.");
                uri = location.IsAbsoluteUri ? location : new Uri(uri, location);
                continue;
            }
            if (!response.IsSuccessStatusCode)
            {
                int status = (int)response.StatusCode;
                response.Dispose();
                throw new HttpRequestException("Release request failed (HTTP " + status + ").");
            }
            return response;
        }
        throw new InvalidDataException("Too many release redirects.");
    }

    private static bool Trusted(Uri uri, bool api) =>
        uri.IsAbsoluteUri && uri.Scheme == Uri.UriSchemeHttps && uri.IsDefaultPort &&
        string.IsNullOrEmpty(uri.UserInfo) &&
        (api ? uri == Latest : uri.IdnHost is "github.com" or "release-assets.githubusercontent.com" or "objects.githubusercontent.com");

    private static async Task<byte[]> ReadLimitedAsync(HttpResponseMessage response, int limit, CancellationToken token)
    {
        if (response.Content.Headers.ContentLength > limit) throw new InvalidDataException("Release response is too large.");
        await using var stream = await response.Content.ReadAsStreamAsync(token).ConfigureAwait(false);
        using var result = new MemoryStream();
        byte[] buffer = new byte[8192];
        int read;
        while ((read = await stream.ReadAsync(buffer, token).ConfigureAwait(false)) != 0)
        {
            if (result.Length + read > limit) throw new InvalidDataException("Release response is too large.");
            result.Write(buffer, 0, read);
        }
        return result.ToArray();
    }

    public void Dispose() => _client.Dispose();
}
