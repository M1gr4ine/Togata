using System.Globalization;
using System.Text.Json.Serialization;

namespace Togata.Core;

// A mark never duplicates a stream URL or a path to the original film.
public sealed record FrameMark(string Name,string MovieId,string Identity,string Title,int Year,double Position,double Duration,DateTimeOffset Taken)
{
    [JsonIgnore] public bool Valid => Name is {Length:30} && Name.StartsWith("Togata-",StringComparison.Ordinal)
        && Name.EndsWith(".png",StringComparison.Ordinal) && DateTime.TryParseExact(Name.AsSpan(7,19),
            "yyyyMMdd-HHmmss-fff",CultureInfo.InvariantCulture,DateTimeStyles.None,out _)
        && !string.IsNullOrWhiteSpace(Title) && !string.IsNullOrWhiteSpace(MovieId) && !string.IsNullOrWhiteSpace(Identity)
        && double.IsFinite(Position) && Position>=0 && double.IsFinite(Duration) && Duration>=0;
    public static string Filename(DateTime now)=>now.ToString("'Togata-'yyyyMMdd-HHmmss-fff'.png'",CultureInfo.InvariantCulture);
    public static FrameMark Create(Film f,double position,double duration,DateTimeOffset now)
        => new(Filename(now.LocalDateTime),f.Id,f.Identity,f.Title,f.Year,Math.Max(0,position),Math.Max(0,duration),now);

    public Film? Find(IEnumerable<Film> movies)
        => movies.FirstOrDefault(f=>(f.Id==MovieId || f.Identity==Identity) &&
            (Year<=0 || Year==f.Year) && Catalog.SameCut((int)Math.Min(Duration,86400),f.DurationSeconds));

    public string PathIn(string folder)
    {
        if(!Valid) throw new InvalidDataException("无效的画面记录。");
        return Path.Combine(folder,Name);
    }

    public bool Ready(string folder)
    {
        if(!Valid) return false;
        try
        {
            var path=PathIn(folder);
            var file=new FileInfo(path);
            if(!file.Exists || file.Length is <45 or >134217728 || file.Attributes.HasFlag(FileAttributes.ReparsePoint)) return false;
            using var stream=new FileStream(path,FileMode.Open,FileAccess.Read,FileShare.Read);
            Span<byte> header=stackalloc byte[8];
            stream.ReadExactly(header);
            if (!header.SequenceEqual((ReadOnlySpan<byte>)[137,80,78,71,13,10,26,10])) return false;
            stream.Seek(-8,SeekOrigin.End);
            stream.ReadExactly(header);
            return header.SequenceEqual((ReadOnlySpan<byte>)[73,69,78,68,174,66,96,130]);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return false; }
    }
}
