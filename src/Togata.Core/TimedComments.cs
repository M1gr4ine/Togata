using System.Globalization;
using System.IO.Compression;
using System.Text;
using System.Text.Json;
using System.Xml;

namespace Togata.Core;

public readonly record struct TimedComment(double Seconds, string Text, int Mode, int Color);
public sealed record CommentScript(string Content, int Count);

public static class TimedComments
{
    public const int MaxBytes=6*1024*1024;
    private const int MaxLines=30000;
    public static IReadOnlyList<TimedComment> Parse(byte[] data, CancellationToken token=default)
    {
        if (data.Length==0 || data.Length>MaxBytes) throw new InvalidDataException("弹幕文件为空或过大。");
        var first=First(data);
        if (first is not ('<' or '{' or '['))
        {
            using var input=new MemoryStream(data,false);
            using Stream compressed=data.AsSpan().StartsWith(new byte[]{0x1f,0x8b})
                ? new GZipStream(input,CompressionMode.Decompress)
                : data[0]==0x78 && data.Length>1 && (data[0]*256+data[1])%31==0
                    ? new ZLibStream(input,CompressionMode.Decompress)
                    : new DeflateStream(input,CompressionMode.Decompress);
            using var inflated=new MemoryStream();
            var part=new byte[16384];
            int n;
            while ((n=compressed.Read(part))>0)
            {
                token.ThrowIfCancellationRequested();
                if (inflated.Length+n>MaxBytes) throw new InvalidDataException("弹幕数据过大。");
                inflated.Write(part,0,n);
            }
            data=inflated.ToArray();
            first=First(data);
        }
        var result=new List<TimedComment>();
        void Add(string? fields, string? line, int colorIndex)
        {
            token.ThrowIfCancellationRequested();
            if (string.IsNullOrWhiteSpace(line) || line.Length>320 || string.IsNullOrWhiteSpace(fields) || fields.Length>512) return;
            var parts=fields.Split(',',5);
            if (parts.Length<=colorIndex || !double.TryParse(parts[0],NumberStyles.Float,CultureInfo.InvariantCulture,out double time)
                || !double.IsFinite(time) || time<0 || time>=24*3600 || !int.TryParse(parts[1],out int mode)
                || mode is <1 or >6) return;
            if (!int.TryParse(parts[colorIndex],out int color) || color is <0 or >0xffffff) color=0xffffff;
            var message=PlainText(line);
            if (message.Length>0) result.Add(new(time,message,mode,color));
        }
        if (first=='<')
        {
            using var xml=XmlReader.Create(new MemoryStream(data,false),new XmlReaderSettings
            {
                DtdProcessing=DtdProcessing.Prohibit,XmlResolver=null,MaxCharactersInDocument=MaxBytes,
                IgnoreComments=true,IgnoreWhitespace=true,IgnoreProcessingInstructions=true
            });
            while (!xml.EOF && result.Count<MaxLines)
            {
                if (xml.Depth>8) throw new InvalidDataException("弹幕格式异常。");
                if (xml.NodeType==XmlNodeType.Element && xml.LocalName=="d")
                {
                    var fields=xml.GetAttribute("p");
                    Add(fields,xml.ReadElementContentAsString(),3);
                }
                else xml.Read();
            }
        }
        else if (first is '{' or '[')
        {
            using var json=JsonDocument.Parse(data.AsMemory(data.AsSpan().StartsWith(Encoding.UTF8.Preamble)?3:0),new(){MaxDepth=12});
            var rows=json.RootElement;
            if (rows.ValueKind==JsonValueKind.Object && rows.TryGetProperty("comments",out var comments)) rows=comments;
            if (rows.ValueKind!=JsonValueKind.Array) throw new InvalidDataException("没有可读的弹幕列表。");
            foreach(var row in rows.EnumerateArray())
            {
                if (result.Count>=MaxLines) break;
                if (row.ValueKind==JsonValueKind.Object && row.TryGetProperty("p",out var p) && row.TryGetProperty("m",out var m)
                    && p.ValueKind==JsonValueKind.String && m.ValueKind==JsonValueKind.String) Add(p.GetString(),m.GetString(),2);
            }
        }
        else throw new InvalidDataException("请使用 B 站 XML 或弹弹play JSON。");
        result.Sort(static (a,b)=>a.Seconds.CompareTo(b.Seconds));
        return result;
    }

    private static char First(ReadOnlySpan<byte> input)
    {
        if(input.StartsWith(Encoding.UTF8.Preamble)) input=input[3..];
        foreach(var c in input) if(c>32) return (char)c;
        return '\0';
    }

    // Untrusted comments are text, never ASS overrides, library commands or file references.
    private static string PlainText(string raw)
    {
        var text=new StringBuilder();
        foreach(var r in raw.EnumerateRunes())
        {
            if (text.Length>=98) { text.Append('…'); break; }
            if (Rune.IsWhiteSpace(r))
            {
                if(text.Length>0 && text[^1]!=' ') text.Append(' ');
                continue;
            }
            if(Rune.GetUnicodeCategory(r) is UnicodeCategory.Control or UnicodeCategory.Format or UnicodeCategory.PrivateUse) continue;
            text.Append(r.Value switch { 123=>"｛",125=>"｝",92=>"＼",_=>r.ToString() });
        }
        return text.ToString().TrimEnd();
    }

    public static CommentScript Compose(IReadOnlyList<TimedComment> rows, double movieDuration, double aspect,
        int density=1, int opacity=82, string? blocked=null, CancellationToken token=default)
    {
        // Uniform velocity and width-based spacing keep two lines in a lane from overtaking each other.
        int height=(int)Math.Round(1280/Math.Clamp(double.IsFinite(aspect)?aspect:1.78,1,3));
        int size=Math.Clamp(height/22,24,34), pitch=size+10;
        int lanes=Math.Min(Math.Max(3,(height/2-16)/pitch),density switch {0=>3,2=>10,_=>6});
        var free=new double[lanes];
        var clear=new double[lanes];
        var filter=(blocked??"").Split([',','，','\n',';','；'],StringSplitOptions.TrimEntries|StringSplitOptions.RemoveEmptyEntries).Take(32).ToArray();
        var recent=new Dictionary<string,double>(StringComparer.OrdinalIgnoreCase);
        int alpha=255-Math.Clamp(opacity,20,100)*255/100;
        var script=new StringBuilder(1024);
        script.AppendLine("[Script Info]").AppendLine("ScriptType: v4.00+").AppendLine("PlayResX: 1280")
            .Append("PlayResY: ").AppendLine(height.ToString(CultureInfo.InvariantCulture))
            .AppendLine("WrapStyle: 2").AppendLine("ScaledBorderAndShadow: yes")
            .AppendLine("[V4+ Styles]")
            .AppendLine("Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding")
            .AppendLine($"Style: Chat,Microsoft YaHei,{size},&H00FFFFFF,&H00FFFFFF,&H00202020,&H40000000,-1,0,0,0,100,100,0,0,1,1.5,0.5,7,0,0,0,1")
            .AppendLine("[Events]")
            .AppendLine("Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text");
        const double speed=185;
        int count=0;
        foreach(var row in rows)
        {
            token.ThrowIfCancellationRequested();
            double t=row.Seconds;
            if (!double.IsFinite(t) || t<0 || t>=86400 || movieDuration>0 && t>=movieDuration ||
                row.Mode is <1 or >6 || string.IsNullOrWhiteSpace(row.Text)) continue;
            var text=PlainText(row.Text);
            if (text.Length==0 || recent.TryGetValue(text,out double last) && t-last<7 ||
                filter.Any(word=>text.Contains(word,StringComparison.OrdinalIgnoreCase))) continue;
            bool fixedLine=row.Mode is 4 or 5;
            int lane=fixedLine ? Array.FindIndex(clear,when=>when<=t) : -1;
            if(lane<0) { fixedLine=false; lane=Array.FindIndex(free,when=>when<=t); }
            if(lane<0) continue;
            int width=(int)Math.Ceiling(text.EnumerateRunes().Sum(r=>r.IsAscii ? .75 : 1.09)*size)+16;
            if(width>2750) continue;
            fixedLine&=width<1170;
            int y=15+lane*pitch;
            var motion=fixedLine ? $"\\an8\\pos(640,{y})" : $"\\an7\\move(1280,{y},-{width},{y})";
            var end=t+(fixedLine?4.1:(1280+width)/speed);
            clear[lane]=end+.2;
            free[lane]=fixedLine ? end+.2 : t+(width+54)/speed;
            int rgb=row.Color;
            int bgr=((rgb&255)<<16)|(rgb&0xff00)|((rgb>>16)&255);
            if((rgb&255)+((rgb>>8)&255)+((rgb>>16)&255)<210) bgr=0xffffff;
            script.Append("Dialogue: 0,").Append(Stamp(t)).Append(',').Append(Stamp(end))
                .Append(",Chat,,0,0,0,,{").Append(motion).Append("\\alpha&H").Append(alpha.ToString("X2"))
                .Append("&\\c&H").Append(bgr.ToString("X6")).Append("&}").AppendLine(text);
            recent[text]=t;
            count++;
            if (script.Length>3_000_000 || count==20000) break;
        }
        return new(script.ToString(),count);
    }

    private static string Stamp(double seconds)
    {
        long cs=(long)Math.Round(seconds*100);
        return FormattableString.Invariant($"{cs/360000}:{cs/6000%60:00}:{cs/100%60:00}.{cs%100:00}");
    }
}
