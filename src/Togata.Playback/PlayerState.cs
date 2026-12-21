namespace Togata.Playback;

public sealed record MediaTrack(int Id, string Type, string Title, string Language, bool IsSelected, bool IsExternal);

/// <summary>Elapsed times from entering loadfile to receiving mpv events, not a presentation timestamp.</summary>
public sealed record PlaybackStart(string Source, double FileLoadedMs, double RestartMs);

public sealed record PlayerState
{
    public string Source { get; init; } = "";
    public string Title { get; init; } = "";
    public string VideoCodec { get; init; } = "";
    public string AudioCodec { get; init; } = "";
    public string HardwareDecoder { get; init; } = "";
    public string PixelFormat { get; init; } = "";
    public string ColorPrimaries { get; init; } = "";
    public string ColorTransfer { get; init; } = "";
    public double Position { get; init; }
    public double Duration { get; init; }
    public double Volume { get; init; } = 100;
    public double Speed { get; init; } = 1;
    public double CacheSeconds { get; init; }
    public double BtResumeSeconds { get; init; }
    public double Fps { get; init; }
    public bool IsPaused { get; init; }
    public bool IsMuted { get; init; }
    public bool HasComments { get; init; }
    public bool IsLoading { get; init; }
    public bool IsBuffering { get; init; }
    public bool IsPlaying { get; init; }
    public int Width { get; init; }
    public int Height { get; init; }
    public int DroppedFrames { get; init; }
    public IReadOnlyList<MediaTrack> Tracks { get; init; } = Array.Empty<MediaTrack>();
}
