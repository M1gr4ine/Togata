using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using Togata.Streaming;
using static Togata.Playback.MpvNative;

[assembly: System.Runtime.CompilerServices.InternalsVisibleTo("Togata.Online")]

namespace Togata.Playback;

/// <summary>
/// One native client per video surface. All commands and callbacks are serialized
/// on a background thread. Post callbacks to the UI without blocking this thread.
/// Keep the parent HWND alive through disposal.
/// </summary>
public sealed class MpvPlayer : IDisposable, IAsyncDisposable
{
    private readonly nint _handle;
    private readonly Thread _thread;
    private readonly object _gate = new();
    private readonly LinkedList<(Action Execute, string? Key, long Due)> _commands = new();
    private readonly TaskCompletionSource _closed = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private volatile bool _closing;
    private volatile PlayerState _state = new();
    private int _generation;

    // Owned by the worker. A loadfile reply carries a playlist entry id even
    // when the previous file is still draining. Ignore old events until the
    // matching START_FILE, including when a URL is reopened immediately.
    private long _entry, _active, _loadTime, _seekTime;
    private double? _loadedMs;
    private bool _started, _seekObserved, _metadataDirty;
    private long _nextRefresh;
    private HlsStream? _hls;
    private MpvTorrentInput? _torrentInput;
    private BtBufferPolicy? _btBuffer;
    private double? _pendingBtPosition;
    private Action? _interruptOnSeek;
    private bool _networkFile;
    private long _lastSeekRestart;
    private int _commentTrack;

    public PlayerState State => _state;
    public string Version { get; }
    public event Action<PlayerState>? StateChanged;
    public event Action<PlaybackStart>? PlaybackStarted;
    public event Action<double>? SeekCompleted;
    public event Action<string>? Error;
    public event Action? Ended;

    public MpvPlayer(nint hwnd, bool headless = false, bool headlessGpu = false)
    {
        if (!headless && hwnd == 0)
            throw new ArgumentException("播放窗口尚未就绪。", nameof(hwnd));
        uint version = mpv_client_api_version();
        if (version >> 16 != 2 || (version & 0xffff) < 7)
            throw new NotSupportedException("需要 libmpv 客户端 API 2.7 或兼容的 2.x 版本。");
        _handle = mpv_create();
        if (_handle == 0) throw new InvalidOperationException("无法创建 libmpv。");
        try
        {
            MpvOptions.Configure(_handle, hwnd, headless, headlessGpu);
            Check(mpv_initialize(_handle), "初始化 libmpv");
            Version = Get(_handle, "mpv-version");
            // MPV_FORMAT_NONE is a change signal. Read fresh data after
            // draining events so stale properties cannot leak across loads.
            Check(mpv_observe_property(_handle, 1, "track-list", 0), "track-list");
            Check(mpv_observe_property(_handle, 2, "paused-for-cache", 0), "paused-for-cache");
            Check(mpv_observe_property(_handle, 3, "pause", 0), "pause");
            _thread = new Thread(Run) { IsBackground = true, Name = "Togata · mpv" };
            _thread.Start();
        }
        catch
        {
            mpv_terminate_destroy(_handle);
            throw;
        }
    }

    public void Load(string source, double startSeconds = 0) => Load(source,startSeconds,false);
    public void Load(string source, double startSeconds, bool paused, bool torrent=false)
        =>LoadCore(source,startSeconds,paused,torrent,probe:false);

    // Batch checks only need a moving first frame. Keep the normal playback
    // read-ahead policy separate from the byte-limited probe.
    public void LoadTorrentProbe(string source)=>LoadCore(source,0,false,true,probe:true);

    public void LoadTorrent(string source,double startSeconds,bool paused,long length,
        Func<long,byte[],int,CancellationToken,ValueTask<int>> readAt)
    {
        ArgumentNullException.ThrowIfNull(readAt);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(length);
        LoadCore(source,startSeconds,paused,true,false,new(length,readAt));
    }

    private void LoadCore(string source,double startSeconds,bool paused,bool torrent,bool probe,
        MpvTorrentInput.Source? input=null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(source);
        bool hls = MpvOptions.ValidateSource(source);
        var relay = hls ? HlsStream.Find(source) : null;
        var options = new List<string>();
        var buffer=torrent && !probe ? new BtBufferPolicy(input?.Length??0,startSeconds) : null;
        if(torrent)
        {
            options.Add("network-timeout=85");
            // Scope these options to this playlist entry. Never delay the
            // initial frame or a new seek to fill the entire read-ahead window.
            if(buffer!=null)
                options.Add($"cache=yes,cache-secs=240,demuxer-max-bytes={buffer.ForwardMiB}MiB,demuxer-max-back-bytes=32MiB,"+
                    $"cache-pause=yes,cache-pause-initial=no,cache-pause-wait={Number(buffer.ResumeSeconds)}");
        }
        if (startSeconds != 0) options.Add("start=" + Number(Math.Max(0, startSeconds)));
        if (hls)
        {
            // Only a network HLS input may follow references. Force the HLS
            // demuxer, keeping plain M3U/PLS expansion off even if mislabeled.
            options.Add("access-references=yes,demuxer=lavf,demuxer-lavf-format=hls");
            // Our relay already fetches one segment ahead. FFmpeg's own
            // lookahead otherwise blocks delivery awaiting the next header.
            if (relay != null) options.Add("demuxer-lavf-o-add=http_multiple=0");
        }
        Queue(() =>
        {
            Set("pause", paused?"yes":"no");
            if (_commentTrack!=0) Set("secondary-sid","no");
            _commentTrack=0;
            Set("sid","auto");
            if(input!=null)_torrentInput??=new MpvTorrentInput(_handle);
            _torrentInput?.Select(input);
            _interruptOnSeek=null;
            _btBuffer=buffer;
            _pendingBtPosition=null;
            _loadTime = Stopwatch.GetTimestamp();
            _entry = options.Count == 0
                ? Command(_handle, "loadfile", source, "replace")
                : Command(_handle, "loadfile", input?.Uri??source, "replace", "-1", string.Join(',', options));
            if (_entry <= 0) throw new InvalidOperationException("libmpv 未返回有效的媒体编号。");
            _hls = relay;
            _networkFile = !hls && !Path.IsPathFullyQualified(source);
            _lastSeekRestart = 0;
            _active = _seekTime = 0;
            _started = _seekObserved = false;
            _loadedMs = null;
            Publish(EmptyState() with { Source = source, IsLoading = true });
        }, replace: true);
    }

    public void Play() => Queue(() => Set("pause", "no"));
    public void Pause() => Queue(() => Set("pause", "yes"));
    public void TogglePause() => Queue(() => Command(_handle, "cycle", "pause"));
    public void Seek(double seconds, bool exact = false) =>
        EnqueueSeek(Math.Max(0, seconds), exact, relative: false);
    public void SeekRelative(double deltaSeconds) => EnqueueSeek(deltaSeconds, exact: true, relative: true);
    public void SetVolume(double volume) => SetNumber("volume", Math.Clamp(volume, 0, 100));
    public void SetMuted(bool muted) => Queue(() => Set("mute", muted ? "yes" : "no"));
    public void SetSpeed(double speed) => SetNumber("speed", Math.Clamp(speed, 0.25, 4));
    public void SelectAudio(int id) => SetNumber("aid", id);
    // This overlay is independent of primary subtitles and the secondary comment track.
    internal volatile int SpeechOverlayCount;
    public void ShowSpeech(string? text)
    {
        string safe=string.IsNullOrWhiteSpace(text)?"":new string(text.Take(160)
            .Select(c=>c switch {'\\'=>'＼','{'=>'｛','}'=>'｝',_=>char.IsControl(c)?' ':c}).ToArray()).Trim();
        var data=safe.Length==0?"":@"{\an2\pos(640,639)\q0\fnMicrosoft YaHei\fs34\b1\bord2\shad1\1c&HFFFFFF&\3c&H000000&}"+safe;
        Queue(()=>
        {
            try {Command(_handle,"osd-overlay","73",data.Length==0?"none":"ass-events",data,"1280","720","10"); SpeechOverlayCount++;}
            catch(InvalidOperationException){ /* unavailable OSD must not stop playback */ }
        },key:"speech-osd");
    }

    public void SelectSubtitle(int id) => Queue(() => Set("sid", id == 0 ? "no" : Number(id)));

    // mpv/libass renders timed events in the video texture. Seeking, changing speed,
    // resizing and pausing therefore require no UI timer or per-frame copies.
    public void SetTimedComments(string? script, double delaySeconds=0) =>
        _=InstallTimedCommentsAsync(script,delaySeconds);

    // Acknowledgement belongs to this specific command, so a previous active
    // track cannot be mistaken for a newly requested version or density.
    public Task<bool> InstallTimedCommentsAsync(string? script,double delaySeconds=0,CancellationToken token=default)
    {
        if(script!=null && (!script.StartsWith("[Script Info]",StringComparison.Ordinal)
            || script.Length>3_001_024 || script.Contains('\0')))
            throw new ArgumentException("无效的弹幕轨道。",nameof(script));
        if (token.IsCancellationRequested) return Task.FromCanceled<bool>(token);
        var installed=new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        int generation=Volatile.Read(ref _generation);
        Queue(()=>
        {
            if (token.IsCancellationRequested || generation!=Volatile.Read(ref _generation) || !Current || !_loadedMs.HasValue)
            {
                installed.TrySetResult(false);
                return;
            }
            try
            {
                ApplyTimedComments(script,delaySeconds);
                installed.TrySetResult(script==null ? _commentTrack==0 :
                    _commentTrack>0 && Text("secondary-sid")==Number(_commentTrack));
            }
            catch (Exception)
            {
                // Optional, untrusted text must never fail the video route.
                installed.TrySetResult(false);
            }
        });
        return installed.Task.WaitAsync(token);
    }

    private void ApplyTimedComments(string? script,double delaySeconds)
    {
        _metadataDirty=true;
        if (_commentTrack!=0)
        {
            Set("secondary-sid","no");
            Command(_handle,"sub-remove",Number(_commentTrack));
            _commentTrack=0;
        }
        if (script==null) return;
        Set("secondary-sub-ass-override","no");
        Set("secondary-sub-delay",Number(Math.Clamp(delaySeconds,-600,600)));
        var subs=ReadTracks().Where(t=>t.Type=="sub").ToList();
        int primary=subs.FirstOrDefault(t=>t.IsSelected)?.Id??0;
        Command(_handle,"sub-add","memory://"+script,"auto","Togata · 弹幕","und");
        int id=ReadTracks().FirstOrDefault(t=>t.Type=="sub" && t.IsExternal && !subs.Any(prior=>prior.Id==t.Id))?.Id??0;
        if(id==0) throw new InvalidOperationException("未能加载弹幕轨道。");
        _commentTrack=id;
        try
        {
            if(Text("sid")!= (primary==0?"no":Number(primary))) Set("sid",primary==0?"no":Number(primary));
            Set("secondary-sid",Number(id));
        }
        catch
        {
            Command(_handle,"sub-remove",Number(id));
            _commentTrack=0;
            throw;
        }
    }

    public void SetCommentDelay(double seconds) => SetNumber("secondary-sub-delay",Math.Clamp(seconds,-600,600));
    public void SetCaptionDelay(double seconds) => SetNumber("sub-delay",Math.Clamp(seconds,-600,600));

    // Rewritten playlist captions and locally translated WebVTT stay in memory.
    // Do not expose a playlist's locations or the cue text as a track title.
    public void AddWebVtt(ReadOnlyMemory<byte> data)
    {
        if (data.Length is <8 or >2*1024*1024 || !data.Span.StartsWith("WEBVTT"u8) || data.Span.Contains((byte)0))
            throw new InvalidDataException("无效的 WebVTT 字幕。");
        string text=new System.Text.UTF8Encoding(false,true).GetString(data.Span);
        if(!text.Contains("-->",StringComparison.Ordinal)) throw new InvalidDataException("空白的字幕轨。");
        Queue(()=>Command(_handle,"sub-add","memory://"+text,"select","Togata · 随片字幕","und"));
    }

    public void AddSubtitle(string path)
    {
        MpvOptions.ValidateLocalPath(path);
        Queue(() => Command(_handle, "sub-add", path, "select"));
    }

    // Read the currently rendered cue on the same thread as load/seek/stop.
    // This is an on-demand diagnostic. Do not poll cue text during normal playback.
    internal Task<string> ReadSubtitleAsync(CancellationToken cancellation)
    {
        cancellation.ThrowIfCancellationRequested();
        var cue = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        Queue(() =>
        {
            try { cue.TrySetResult(Text("sub-text")); }
            catch (Exception e) { cue.TrySetException(e); }
        });
        return cue.Task.WaitAsync(TimeSpan.FromSeconds(2), cancellation);
    }

    public void Screenshot(string path)
    {
        MpvOptions.ValidateLocalPath(path);
        if (Path.GetExtension(path).ToLowerInvariant() is not (".png" or ".jpg" or ".jpeg"))
            throw new ArgumentException("截图请使用 PNG 或 JPEG。", nameof(path));
        Queue(() => Command(_handle, "screenshot-to-file", path, "subtitles"));
    }

    public void Stop() => Queue(() =>
    {
        _torrentInput?.Select(null);
        _interruptOnSeek=null;
        _btBuffer=null;
        Command(_handle, "stop");
        _hls = null;
        _entry = _active = _seekTime = 0;
        _started = false;
        Publish(EmptyState());
    }, replace: true);

    private void EnqueueSeek(double seconds, bool exact, bool relative)
    {
        string value = Number(seconds);
        Queue(() =>
        {
            if (_entry == 0 || _loadedMs == null) return;
            long start = Stopwatch.GetTimestamp();
            // A -> B -> A can coalesce back to a still-pending A. Do not
            // cancel the very piece needed to satisfy the last command.
            if(_btBuffer!=null && exact && !relative && _seekTime!=0 &&
                _pendingBtPosition==seconds && Elapsed(_seekTime)<1000)return;
            _pendingBtPosition=_btBuffer!=null && exact && !relative ? seconds : null;
            if (exact && !relative)
            {
                // time-pos queues an absolute seek without the delay used by
                // mpv's key-repeat command. hr-seek=absolute retains precision.
                bool outside = (_hls!=null || _btBuffer!=null) && OutsideCache(_handle,seconds);
                _interruptOnSeek=null;
                if(_btBuffer!=null)
                {
                    if(outside)_interruptOnSeek=_torrentInput?.CaptureInterrupt();
                    _btBuffer.Seek(seconds);
                    SetBtRecovery(Number(_btBuffer.ResumeSeconds));
                }
                Set("time-pos", value);
                _hls?.PrepareSeek(seconds, outside);
            }
            else Command(_handle, "seek", value, relative ? "relative+exact" : "absolute+keyframes");
            _seekTime = start;
            _seekObserved = false;
        }, key: relative ? null : "seek", exactTarget: exact && !relative ? seconds : null);
    }

    private static string Number(double value) => double.IsFinite(value)
        ? value.ToString("0.########", CultureInfo.InvariantCulture)
        : throw new ArgumentOutOfRangeException(nameof(value));

    private void SetNumber(string key, double value)
    {
        string text = Number(value);
        Queue(() => Set(key, text), key: key);
    }

    private void Set(string key, string value) => Check(mpv_set_property_string(_handle, key, value), key);

    private void SetBtRecovery(string seconds)
    {
        // A file can close between the last restart and this update.
        int result=mpv_set_property_string(_handle,"file-local-options/cache-pause-wait",seconds);
        if(result<0)Trace.TraceWarning("BT cache recovery: {0}",Message(result));
    }

    private void Queue(Action execute, bool replace = false, string? key = null, double? exactTarget = null)
    {
        lock (_gate)
        {
            ObjectDisposedException.ThrowIf(_closing, this);
            if (replace)
            {
                int generation = Interlocked.Increment(ref _generation);
                var issue = execute;
                execute = () =>
                {
                    if (generation == Volatile.Read(ref _generation)) issue();
                };
            }
            // Only consecutive absolute targets or values can replace each other.
            // A relative seek or any intervening command preserves ordering.
            var state = _state;
            long due = exactTarget is double target && Math.Abs(target - state.Position) > 1 &&
                       (target < state.Position || target > state.Position + state.CacheSeconds)
                ? Stopwatch.GetTimestamp() + Stopwatch.Frequency * 64 / 1000 : 0;
            if (key != null && _commands.Last is { } last && last.Value.Key == key)
            {
                last.Value = (execute, key, due);
                if (due == 0) mpv_wakeup(_handle);
                return;
            }
            _commands.AddLast((execute, key, due));
            mpv_wakeup(_handle);
        }
    }

    private Action? NextCommand()
    {
        lock (_gate)
        {
            if (_commands.First is not { } first || RemainingDelay() > 0) return null;
            _commands.RemoveFirst();
            return first.Value.Execute;
        }
    }

    private void Run()
    {
        try
        {
            while (!_closing)
            {
                // Drain events before each new command. Only poll the timeline
                // while playing or refilling BT data, including user pauses.
                bool refresh = false;
                var ev = Wait(TimeoutSeconds());
                while (!_closing && ev.Id != EventId.None)
                {
                    Handle(ev);
                    refresh = true;
                    ev = Wait(0);
                }
                if (_closing) break;
                if (NextCommand() is { } command)
                {
                    try { command(); }
                    catch (Exception ex) { Report(ex.Message); }
                    refresh = true;
                }
                if (refresh || PollTimeline) Refresh(timelineOnly: !refresh);
            }
        }
        catch (Exception ex) { Report(ex.Message); }
        finally
        {
            lock (_gate) _closing = true;
            _torrentInput?.Select(null);
            mpv_terminate_destroy(_handle);
            GC.KeepAlive(_torrentInput);
            _closed.TrySetResult();
        }
    }

    private bool PollTimeline => _state.IsPlaying || (_btBuffer!=null && _started &&
        (_state.IsBuffering || _state.IsPaused));

    private double TimeoutSeconds()
    {
        lock (_gate)
            if (_commands.Count != 0) return RemainingDelay();
        if (!PollTimeline) return -1;
        return Math.Max(0, (_nextRefresh - Stopwatch.GetTimestamp()) / (double)Stopwatch.Frequency);
    }

    // A remote file can block the demuxer in an old HTTP Range open. Aborting
    // that socket makes libavformat retry the same offset. During rapid jumps
    // coalesce for 64 ms before starting another distant Range. A single seek,
    // a local file, a nearby target or an intervening command goes immediately.
    // The worker waits in mpv_wait_event, so pause, stop and disposal wake it.
    private double RemainingDelay()
    {
        if (!_networkFile || _commands.Count != 1 || _commands.First!.Value.Due == 0 ||
            (_seekTime == 0 && (_lastSeekRestart == 0 || Elapsed(_lastSeekRestart) > 400))) return 0;
        // Redirecting the BT piece picker for every intermediate request
        // wastes the peer's in-flight blocks. While a jump is outstanding
        // allow a 150 ms quiet interval for the final distant target.
        double remaining=(_commands.First.Value.Due-Stopwatch.GetTimestamp())/(double)Stopwatch.Frequency;
        return Math.Max(0,remaining+(_btBuffer!=null && _seekTime!=0 ? .086 : 0));
    }

    private Event Wait(double timeout) => Marshal.PtrToStructure<Event>(mpv_wait_event(_handle, timeout));

    private void Handle(Event ev)
    {
        switch (ev.Id)
        {
            case EventId.Shutdown:
                lock (_gate) _closing = true;
                break;
            case EventId.QueueOverflow:
                Report("播放事件队列溢出，请重新打开影片。");
                break;
            case EventId.StartFile:
                _active = Marshal.ReadInt64(ev.Data);
                break;
            case EventId.EndFile:
                var end = Marshal.PtrToStructure<EndFile>(ev.Data);
                if (_entry == 0 || _entry != end.PlaylistEntryId) break;
                bool readFailed=_torrentInput?.Failed==true;
                _torrentInput?.Select(null);
                _interruptOnSeek=null;
                _btBuffer=null;
                _hls = null;
                _active = _entry = _seekTime = 0;
                _started = false;
                Publish(_state with
                {
                    IsLoading = false,
                    IsPlaying = false,
                    IsBuffering = false,
                    Position = end.Reason == 0 && !readFailed && _state.Duration > 0 ? _state.Duration : _state.Position
                });
                if (readFailed) Report("BT 视频读取中断，可重试或在「画质」换源。");
                else if (end.Reason == 0) Notify(() => Ended?.Invoke());
                else if (end.Reason == 4) Report($"无法播放影片（{Message(end.Error)}）");
                else if (end.Reason == 5) Report("不支持自动展开播放列表。");
                break;
            case EventId.FileLoaded when Current:
                _loadedMs = Elapsed(_loadTime);
                _metadataDirty = true;
                break;
            case EventId.VideoReconfig:
            case EventId.AudioReconfig:
                _metadataDirty = true;
                break;
            case EventId.PropertyChange:
                if (ev.UserData == 1) _metadataDirty = true;
                break;
            case EventId.Seek when Current:
                _seekObserved = _seekTime != 0;
                if(_seekObserved)_interruptOnSeek?.Invoke();
                _interruptOnSeek=null;
                break;
            case EventId.PlaybackRestart when Current:
                if (!_started && _loadedMs is double loaded)
                {
                    var timing = new PlaybackStart(_state.Source, loaded, Elapsed(_loadTime));
                    _metadataDirty = _started = true;
                    Refresh();
                    Notify(() => PlaybackStarted?.Invoke(timing));
                }
                if (_seekObserved && _seekTime != 0)
                {
                    double elapsed = Elapsed(_seekTime);
                    _lastSeekRestart = Stopwatch.GetTimestamp();
                    _seekTime = 0;
                    Refresh();
                    Notify(() => SeekCompleted?.Invoke(elapsed));
                }
                break;
        }
    }

    private bool Current => _active == _entry && _entry != 0;
    private static double Elapsed(long start) => Stopwatch.GetElapsedTime(start).TotalMilliseconds;


    private string Text(string key) => Get(_handle, key);
    private bool Flag(string key) => GetFlag(_handle, key);
    private double Value(string key, double fallback = 0) => GetNumber(_handle, key, fallback);

    private PlayerState EmptyState() => new()
    {
        Volume = Value("volume", 100),
        Speed = Value("speed", 1),
        IsMuted = Flag("mute")
    };

    private void Refresh(bool timelineOnly = false)
    {
        var state = _state;
        if (!timelineOnly)
        {
            bool paused = Flag("pause");
            bool buffering = Current && Flag("paused-for-cache");
            state = state with
            {
                IsPaused = paused,
                IsMuted = Flag("mute"),
                Volume = Value("volume", 100),
                Speed = Value("speed", 1),
                IsBuffering = buffering,
                IsPlaying = Current && _started && !paused && !buffering,
                IsLoading = _entry != 0 && !_started
            };
        }
        _nextRefresh = Stopwatch.GetTimestamp() + Stopwatch.Frequency / (state.IsPaused ? 2 : 10);
        if (Current && _loadedMs.HasValue)
        {
            state = state with
            {
                Position = Math.Max(0, Value("time-pos", state.Position)),
                Duration = Math.Max(0, Value("duration", state.Duration)),
                CacheSeconds = Math.Max(0, Value("demuxer-cache-duration")),
                DroppedFrames = (int)Value("frame-drop-count")
            };
            if (_metadataDirty)
            {
                _metadataDirty = false;
                string format = Text("video-params/hw-pixelformat");
                state = state with
                {
                    Title = Text("media-title"),
                    VideoCodec = Text("current-tracks/video/codec"),
                    AudioCodec = Text("current-tracks/audio/codec"),
                    HardwareDecoder = Text("hwdec-current"),
                    PixelFormat = format.Length > 0 ? format : Text("video-params/pixelformat"),
                    ColorPrimaries = Text("video-params/primaries"),
                    ColorTransfer = Text("video-params/gamma"),
                    Width = (int)Value("width"),
                    Height = (int)Value("height"),
                    Fps = Value("container-fps"),
                    HasComments = _commentTrack>0 && Text("secondary-sid")==Number(_commentTrack),
                    Tracks = ReadTracks()
                };
            }
        }
        if(_btBuffer is {} bt && Current && _started)
        {
            double prior=bt.ResumeSeconds;
            if(_seekTime==0)bt.Observe(state,Environment.TickCount64);
            if(bt.ResumeSeconds!=prior)SetBtRecovery(Number(bt.ResumeSeconds));
            state=state with {BtResumeSeconds=bt.ResumeSeconds};
        }
        Publish(state);
    }

    private IReadOnlyList<MediaTrack> ReadTracks()
    {
        int count = Math.Clamp((int)Value("track-list/count"), 0, 512);
        var tracks = new List<MediaTrack>(count);
        for (int i = 0; i < count; i++)
        {
            string key = $"track-list/{i}/";
            var type=Text(key+"type");
            var id=(int)Value(key+"id");
            if (_commentTrack>0 && type=="sub" && id==_commentTrack) continue;
            var title=Text(key+"title");
            if (type=="sub")
            {
                if ((Flag(key+"hearing-impaired") || Text(key+"codec") is "eia_608" or "eia_708")
                    && !System.Text.RegularExpressions.Regex.IsMatch(title,@"(?i)\b(CC|SDH)\b|听障|聽障"))
                    title=(title+" CC").Trim();
                if (Flag(key+"forced") && !title.Contains("forced",StringComparison.OrdinalIgnoreCase))
                    title=(title+" Forced").Trim();
            }
            tracks.Add(new MediaTrack(id,type,title,
                Text(key + "lang"), Flag(key + "selected"), Flag(key + "external")));
        }
        return tracks.AsReadOnly();
    }

    private void Publish(PlayerState snapshot)
    {
        if (snapshot == _state) return;
        _state = snapshot;
        Notify(() => StateChanged?.Invoke(snapshot));
    }

    private void Report(string message) => Notify(() => Error?.Invoke(message));

    private void Notify(Action callback)
    {
        if (_closing) return;
        try { callback(); }
        catch (Exception ex) { Trace.TraceError("Togata playback callback: {0}", ex.Message); }
    }

    public ValueTask DisposeAsync()
    {
        lock (_gate)
        {
            if (!_closing)
            {
                _closing = true;
                mpv_wakeup(_handle);
            }
        }
        return new ValueTask(_closed.Task);
    }

    public void Dispose()
    {
        var closing = DisposeAsync();
        if (Thread.CurrentThread != _thread) closing.GetAwaiter().GetResult();
    }
}
