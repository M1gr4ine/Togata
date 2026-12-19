#if TOGATA_STREAMING
namespace Togata.Streaming;

internal static class VideoQuality
#else
namespace Togata.Core;

public static class VideoQuality
#endif
{
    // Scope and anamorphic releases can have fewer active rows than the nominal tier.
    public static int Tier(int width, int height) => (width, height) switch
    {
        (>= 7680, _) or (_, >= 4320) => 4320,
        (>= 3840, _) or (_, >= 2160) => 2160,
        (_, >= 1440) => 1440,
        (>= 1920, _) or (_, >= 1072) => 1080,
        (>= 1280, _) or (_, >= 720) => 720,
        (_, > 0) => height,
        (> 0, _) => 480,
        _ => 0
    };
}
