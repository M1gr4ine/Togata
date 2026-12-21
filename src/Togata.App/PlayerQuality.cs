using System.Diagnostics;
using Togata.Playback;

namespace Togata.App;

public partial class PlayerPane
{
    private QualityMode _playQuality;
    private bool _strictTier, _autoChoice;
    private CancellationTokenSource? _changingGrade;
    private bool _awaitingSize;
    private bool _showingBt=false;

    private void ConfigureQuality(Film movie, MovieSource? selected, bool manual, QualityMode? once=null)
    {
        _autoChoice=!manual && (movie.Origin!=Origin.Personal || movie.Sources.Any(s=>s.IsHls));
        _playQuality=manual && selected!=null ? once??ForSource(selected) : _autoChoice?P.Quality:QualityMode.Highest;
        _strictTier=manual ? selected is {KnownSize:true} && _playQuality!=QualityMode.Highest :
            _autoChoice && P.QualityLocked;
    }
    private static QualityMode ForSource(MovieSource source) => source.KnownSize
        ? QualityPolicy.Choices.First(q=>q.Matches(source)) : QualityMode.Highest;

    private void ReplaceRoute(MovieSource data)
    {
        if (_movie==null) return;
        _movie=_movie with {Sources=_movie.Sources.Select(r=>r.Url==data.Url?data:r).ToArray()};
    }

    // Check the decoded video even if the playlist, file header or saved
    // catalogue already gave us an apparently exact match.
    private bool DecodedSize(PlayerState state)
    {
        if (_source==null || _movie==null) return true;
        if (_movie.Origin==Origin.Community && state.Duration>0 && (state.Duration<1200 ||
            !Catalog.SameCut(_source.DurationSeconds,(int)Math.Round(state.Duration))))
        {
            Fail("实际片长与正片不符，已跳过此线路。",false);
            return false;
        }
        if (state.Width<=0 || state.Height<=0) return true;
        _awaitingSize=false;
        var actual=_source with {Width=state.Width,Height=state.Height,Measured=true,
            MeasuredTiers=_source.Width==state.Width && _source.Height==state.Height?_source.MeasuredTiers:[],
            MasterRevision=_source.Width==state.Width && _source.Height==state.Height?_source.MasterRevision:""};
        _source=actual;
        ReplaceRoute(actual);
        if (_strictTier && !_playQuality.Matches(actual))
        {
            App.Log($"size mismatch requested={_playQuality.Target()} actual={actual.Width}x{actual.Height}");
            Fail($"实际为 {actual.Width}×{actual.Height}，未达到所选 {_playQuality.Title()} 档。可在「画质」选择其他版本。",false);
            return false;
        }
        if (_autoChoice && _playQuality!=QualityMode.Highest && !_playQuality.Matches(actual))
            InfoMessage($"当前播放 {actual.Quality}   ·   {actual.Width}×{actual.Height}");
        return true;
    }

    private void ManualLine(MovieSource source)
    {
        if (_movie==null) return;
        _changingGrade?.Cancel();
        ConfigureQuality(_movie,source,true);
        if (_source?.Url==source.Url && _source.Rank==source.Rank && _playing) return;
        SwitchTo(source);
    }

    private void SwitchTo(MovieSource route)
    {
        _click=Stopwatch.GetTimestamp();
        Commit();
        _tried.Clear();
        ClearNotice();
        Start(route,false);
    }

    private void SwitchGrade(QualityMode desired) => _=SwitchGradeAsync(desired);

    private async Task SwitchGradeAsync(QualityMode desired)
    {
        if (_movie==null || _closing) return;
        _changingGrade?.Cancel();
        using var cancellation=CancellationTokenSource.CreateLinkedTokenSource(_lifetime.Token);
        _changingGrade=cancellation;
        var token=cancellation.Token;
        try
        {
            var lines=_desk.Sources(_movie,desired).Where(SameEdition).ToList();
            var best=lines.FirstOrDefault(s=>s.KnownSize && desired.Matches(s));
            // A second check of the same master must retain the old lease until
            // the new rendition and its own audio/subtitle group are validated.
            var other=lines.Where(s=>s.IsHls && s.TargetHeight!=desired.Target() &&
                (desired==QualityMode.Highest || desired.CanTry(s)))
                .OrderByDescending(s=>s.AvailableTiers.DefaultIfEmpty(0).Max()).Take(4);
            foreach (var master in other)
            {
                if (best!=null && desired!=QualityMode.Highest) break;
                if (best!=null && master.AvailableTiers.DefaultIfEmpty(0).Max()<=best.Rank) continue;
                InfoMessage("正在核对 "+desired.Title()+" 画质");
                try
                {
                    var info=await _desk.Hls.CheckAsync(master.Url,desired.Target(),token);
                    if (token.IsCancellationRequested) return;
                    var option=master with {Width=info.Width, Height=info.Height,Measured=info.Measured,
                        Codec=info.Codec, Discontinuities=info.Discontinuities, OpeningKbps=info.OpeningKbps,
                        AvailableTiers=info.AvailableTiers, MeasuredTiers=info.MeasuredTiers, MasterRevision=info.MasterRevision, TargetHeight=desired.Target(), StartupMs=info.LatencyMs,
                        DurationSeconds=(int)Math.Round(info.DurationSeconds)};
                    if (option.KnownSize && desired.Matches(option) && SameEdition(option) &&
                        ValidVariant(master,option.DurationSeconds) &&
                        (best==null || option.Rank>best.Rank)) best=option;
                }
                catch(Exception ex) when (ex is HttpRequestException or IOException or InvalidDataException or OperationCanceledException
                    or NotSupportedException or FormatException or ArgumentException or OverflowException)
                {
                    if (token.IsCancellationRequested) return;
                }
            }
            if (token.IsCancellationRequested) return;
            // A new verified URL may have arrived during an awaited master probe.
            var late=_desk.Sources(_movie,desired).FirstOrDefault(s=>s.KnownSize && desired.Matches(s) && SameEdition(s));
            if (late!=null && (best==null || late.Rank>best.Rank)) best=late;
            if (best==null) {InfoMessage("暂时没有核实到 "+desired.Title()+" 的同版线路"); return;}
            _playQuality=desired; _strictTier=desired!=QualityMode.Highest;_autoChoice=desired==QualityMode.Highest;
            if (_playing && _source?.Url==best.Url && _source.Rank==best.Rank)
            { InfoMessage("当前画质  "+best.Quality); return; }
            ReplaceRoute(best);
            SwitchTo(best);
        }
        finally { if (_changingGrade==cancellation) _changingGrade=null; }
    }

    private bool ValidVariant(MovieSource master,int seconds) =>
        (_movie?.Origin!=Origin.Community || seconds>=1200) &&
        QualityPolicy.SameRendition(master.DurationSeconds,seconds);

    public void MergeAvailable(IReadOnlyList<Film> films)
    {
        if (_movie==null || _closing || _finished) return;
        var more=films.FirstOrDefault(x=>x.Identity==_movie.Identity);
        if (more==null || more.Sources.All(s=>_movie.Sources.Any(old=>old.Url==s.Url))) return;
        _movie=QualityPolicy.MergeDuringPlayback(_movie,more);
        RefreshLines();
        if (Sheet.IsOpen && _menuAnchor==LineButton)
        {
            if(_showingBt)return; // Late direct results must not dismiss a BT selection or confirmation.
            RenderLines();
        }
        if (_changingGrade!=null) return;
        var best=CompatibleRoute();
        if (best==null) return;
        if (_failed) Start(best,false);
        else ConsiderUpgrade(best);
    }

    private MovieSource? CompatibleRoute()
    {
        if (_movie==null) return null;
        return _desk.Sources(_movie,_playQuality).FirstOrDefault(s=>!_tried.Contains(s.Url) && SameEdition(s) &&
            (!_strictTier || _playQuality.CanTry(s)));
    }

    private bool SameEdition(MovieSource route)
    {
        if (route.Url==_source?.Url) return true;
        int duration=_state.Duration>0 ? (int)Math.Round(_state.Duration)
            : _source?.DurationSeconds>0 ? _source.DurationSeconds : _movie?.DurationSeconds??0;
        return QualityPolicy.SameRendition(duration,route.DurationSeconds);
    }

    private void ConsiderUpgrade(MovieSource? best)
    {
        if (!_autoChoice || _source==null || best==null || _changingGrade!=null ||
            _source.Local || !best.KnownSize || _strictTier || _scrub.HoldsPosition || _finished) return;
        bool wanted=_playQuality==QualityMode.Highest ? best.Rank>_source.Rank :
            _playQuality.Matches(best) && !_playQuality.Matches(_source);
        if(!wanted)return;
        // Late searches must never silently replace another cut, interrupt
        // a seek, or jump between editions midway through a film.
        if (Stopwatch.GetElapsedTime(_click).TotalSeconds<=3 &&
            Catalog.MatchingTimeline(_source.DurationSeconds,best.DurationSeconds) && !_pauseRequested && !_paused)
        {
            // An early upgrade does not make the superseded route a failure.
            // If it cannot open, the last playable edition is still eligible.
            _tried.Remove(_source.Url);
            Start(best,false);
        }
        else if (_playing) InfoMessage("已找到 "+best.Quality+"，可在「画质」切换");
    }
}
