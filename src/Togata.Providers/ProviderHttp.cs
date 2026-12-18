using System.Net;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Togata.Providers;

internal static class ProviderHttp
{
    private const int MaxBytes = 2 * 1024 * 1024;
    private static readonly Regex Html = new("<[^>]*>", RegexOptions.NonBacktracking);
    private static readonly Regex Whitespace = new(@"\s+", RegexOptions.NonBacktracking);
    private static readonly Regex YearPattern = new(@"(?<!\d)(18[89]\d|19\d\d|20\d\d)(?!\d)");
    private static readonly Regex Preview = new(
        @"预告|預告|片花|花絮|解说|解說|片段|番外|幕后|幕後|(?<!\p{L})(?:trailer[s]?|teaser|promo|sample|excerpt|clip[s]?|preview|making of)(?!\p{L})",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

    public static async Task<JsonDocument> ReadAsync(HttpClient client, string url, CancellationToken token)
    {
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
        deadline.CancelAfter(TimeSpan.FromSeconds(12));
        using var request = new HttpRequestMessage(HttpMethod.Get, url);
        request.Headers.Accept.ParseAdd("application/json");
        if (client.DefaultRequestHeaders.UserAgent.Count == 0) request.Headers.UserAgent.ParseAdd("Togata/1.0");
        using var response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, deadline.Token)
            .ConfigureAwait(false);
        response.EnsureSuccessStatusCode();
        var headers = response.Content.Headers;
        if (headers.ContentLength > MaxBytes)
            throw new InvalidDataException("在线源返回的内容超过 2 MiB。");
        // Some JSON endpoints use text/html. Parse exclusively as JSON, never render the body.

        using var bytes = new MemoryStream();
        await using var input = await response.Content.ReadAsStreamAsync(deadline.Token).ConfigureAwait(false);
        var buffer = new byte[16384];
        int count;
        while ((count = await input.ReadAsync(buffer, deadline.Token).ConfigureAwait(false)) > 0)
        {
            if (bytes.Length + count > MaxBytes)
                throw new InvalidDataException("在线源返回的内容超过 2 MiB。");
            bytes.Write(buffer, 0, count);
        }
        deadline.Token.ThrowIfCancellationRequested();
        try
        {
            var data = bytes.ToArray().AsMemory();
            return JsonDocument.Parse(data.Span.StartsWith("\uFEFF"u8) ? data[3..] : data,
                new JsonDocumentOptions { MaxDepth = 32 });
        }
        catch (JsonException e)
        {
            throw new InvalidDataException("在线源未返回有效的 JSON。", e);
        }
    }

    public static JsonElement Field(this JsonElement obj, string key) =>
        obj.ValueKind == JsonValueKind.Object && obj.TryGetProperty(key, out var value) ? value : default;

    public static IEnumerable<JsonElement> Items(this JsonElement obj) =>
        obj.ValueKind == JsonValueKind.Array ? obj.EnumerateArray() : [];

    private static string ReadString(JsonElement field)
    {
        try
        {
            return field.GetString()?.Trim() ?? "";
        }
        catch (InvalidOperationException e)
        {
            // Escaped surrogate pairs are decoded lazily by JsonElement.GetString().
            throw new InvalidDataException("在线源的 JSON 字符串包含无效字符。", e);
        }
    }

    public static string ValueText(this JsonElement field) => field.ValueKind switch
    {
        JsonValueKind.Array => field.Items().FirstOrDefault().ValueText(),
        JsonValueKind.String => ReadString(field),
        JsonValueKind.Number or JsonValueKind.True or JsonValueKind.False => field.ToString(),
        _ => ""
    };

    public static string Text(this JsonElement obj, string key) => obj.Field(key).ValueText();

    public static string Clean(string input, int limit = 180)
    {
        if (input.Length > 16384) input = input[..16384];
        var text = Whitespace.Replace(Html.Replace(WebUtility.HtmlDecode(input), " "), " ").Trim();
        return text.Length > limit ? text[..limit] : text;
    }

    public static bool IsPreview(string text) => Preview.IsMatch(text);
    public static int YearOf(string text) => int.TryParse(YearPattern.Match(text).Value, out var year) ? year : 0;

    public static bool WebUrl(string url, out Uri uri)
    {
        uri = null!;
        if (url.Length is 0 or > 8192 || url.Any(char.IsControl) || url.Contains('\\')
            || !Uri.TryCreate(url, UriKind.Absolute, out var parsed)
            || parsed.Scheme is not ("https" or "http") || parsed.Host.Length == 0
            || parsed.UserInfo.Length != 0 || parsed.Fragment.Length != 0
            || Uri.UnescapeDataString(parsed.AbsoluteUri).Any(char.IsControl)) return false;
        uri = parsed;
        return true;
    }

    public static bool MediaUrl(string url, out Uri uri) => WebUrl(url, out uri)
        && Path.GetExtension(uri.AbsolutePath).ToLowerInvariant() is
            ".mp4" or ".m4v" or ".webm" or ".mkv" or ".mov" or ".m3u8" or ".mpd" or ".avi" or ".ogv";
}
