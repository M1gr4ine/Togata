using System.Net;
using System.Text;
using System.Text.RegularExpressions;

namespace Togata.Translation;

public sealed partial class TimedCaptions
{
    public const int ByteLimit=2*1024*1024;
    public sealed record Cue(int Start,int End,string Text);
    public IReadOnlyList<Cue> Cues { get; }
    private TimedCaptions(List<Cue> cues) => Cues=cues.AsReadOnly();

    // Strict timestamps prevent settings, line breaks or model output from
    // creating a new cue. WebVTT permits omitting hours, SRT uses commas.
    [GeneratedRegex(@"^((?:[0-9]{1,3}:)?[0-5]\d:[0-5]\d[.,]\d{3})[ \t]+-->[ \t]+((?:[0-9]{1,3}:)?[0-5]\d:[0-5]\d[.,]\d{3})(?:[ \t]+.*)?$",RegexOptions.CultureInvariant,100)]
    private static partial Regex Stamp();
    [GeneratedRegex(@"<[^<>]{1,200}>|\{\\[^{}]{1,160}\}",RegexOptions.CultureInvariant,100)]
    private static partial Regex Markup();
    [GeneratedRegex(@"[ \t\r\n\u0085\u2028\u2029]+",RegexOptions.CultureInvariant,100)]
    private static partial Regex WS();

    private static int Time(string text)
    {
        int t=0;
        foreach(var part in text[..^4].Split(':')) t=t*60+int.Parse(part,System.Globalization.CultureInfo.InvariantCulture);
        return checked(t*1000+int.Parse(text[^3..],System.Globalization.CultureInfo.InvariantCulture));
    }
    private static string ShowTime(int t) => FormattableString.Invariant($"{t/3600000:00}:{t/60000%60:00}:{t/1000%60:00}.{t%1000:000}");
    private static string Clean(string s) => WS().Replace(s," ").Trim();

    public static TimedCaptions Parse(ReadOnlySpan<byte> content)
    {
        if (content.IsEmpty || content.Length>ByteLimit || content.Contains((byte)0)) throw new InvalidDataException();
        var text=new UTF8Encoding(false,true).GetString(content).TrimStart('\ufeff');
        var cues=new List<Cue>();
        using var input=new StringReader(text);
        while (input.ReadLine() is { } line)
        {
            if(line.Length>1024)continue;
            if(line is "STYLE" or "REGION" || line=="NOTE" || line.StartsWith("NOTE ",StringComparison.Ordinal))
            {
                while(input.ReadLine() is {Length:>0}) { }
                continue;
            }
            var match=Stamp().Match(line.Trim());
            if(!match.Success) continue;
            int start=Time(match.Groups[1].Value),end=Time(match.Groups[2].Value);
            var prose=new StringBuilder();
            while(input.ReadLine() is { } body && !string.IsNullOrWhiteSpace(body))
            {
                if (prose.Length+body.Length>4096)throw new InvalidDataException();
                prose.Append(' ').Append(body);
            }
            if(end<=start || end>86_400_000)continue;
            string words=Clean(WebUtility.HtmlDecode(Markup().Replace(prose.ToString(),"")));
            if (words.Length==0)continue;
            if (words.Length>640 || words.Contains('\0') || cues.Count>=10000) throw new InvalidDataException();
            cues.Add(new(start,end,words));
        }
        if(cues.Count==0)throw new InvalidDataException("未找到有效的 SRT 或 WebVTT 字幕。");
        return new(cues);
    }

    public byte[] Render(IReadOnlyList<string?> lines)
    {
        if(lines.Count!=Cues.Count)throw new ArgumentException(nameof(lines));
        var output=new StringBuilder("WEBVTT\n\n");
        for (int i=0;i<Cues.Count;i++)
        {
            var cue=Cues[i];
            string words=lines[i] is {Length:>0 and <=1280} t && !string.IsNullOrWhiteSpace(t)?Clean(t):cue.Text;
            if(words.Contains('\0'))throw new InvalidDataException();
            output.Append(ShowTime(cue.Start)).Append(" --> ").Append(ShowTime(cue.End)).Append('\n');
            output.Append(words.Replace("&","&amp;").Replace("<","&lt;").Replace(">","&gt;")
                .Replace("{","&#123;").Replace("}","&#125;")).Append("\n\n");
            if(output.Length>ByteLimit)throw new InvalidDataException();
        }
        if(Encoding.UTF8.GetByteCount(output.ToString())>ByteLimit)throw new InvalidDataException();
        return Encoding.UTF8.GetBytes(output.ToString());
    }
}
