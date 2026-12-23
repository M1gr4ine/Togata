using Togata.Torrent;

namespace Togata.App;

public partial class MainWindow
{
    private Task _btChecking=Task.CompletedTask;
    private readonly HashSet<string> _btTried=[];
    private const long ProbeBytes=64L*1024*1024;
    private readonly Dictionary<string,BtStartup> _btStartup=[];
    internal BtStartup? RecentBt(BtOption option)
    {
        if(BtMeasurement.FingerprintOf(option.Magnet) is not {} key)return null;
        return _btStartup.TryGetValue(key,out var start) && start.Fresh?start:null;
    }
    private bool _expiringStarts;
    internal void KeepStartup(string key,BtStartup start)
    {
        _btStartup.Remove(key);
        if(_btStartup.Count>=8)_btStartup.Remove(_btStartup.First().Key);
        _btStartup[key]=start;
        if(!_expiringStarts)_=ExpireStarts();
    }
    private async Task ExpireStarts()
    {
        _expiringStarts=true;
        while(_btStartup.Count>0)
        {
            await Task.Delay(TimeSpan.FromSeconds(30));
            foreach(var item in _btStartup.Where(pair=>!pair.Value.Fresh).ToArray())
                _btStartup.Remove(item.Key);
        }
        _expiringStarts=false;
    }

    internal async Task<byte[]> ReadBtManifest(BtOption option,CancellationToken token)
    {
        try {return await new BtDirectory(_desk.Http).ReadManifestAsync(option,token).ConfigureAwait(false);}
        catch(InvalidDataException){throw new BtSafetyException("目录清单无效或过大，已停止接收。");}
    }

    private async Task DrainBtCheck()
    {
        CancelBtRead();
        try {await _btChecking.WaitAsync(TimeSpan.FromSeconds(12));}
        catch(Exception e){App.Log("BT stop "+e.GetType().Name);}
    }

    private async void OpenBtCheck()
    {
        if(_leaving || InPlayer)return;
        AbortMatch();
        StopGradeCheck();
        ShowDrawer("核验 BT 片源");
        var status=Paragraph("正在整理本地片库…");
        DrawerBody.Children.Add(status);
        using var work=_btRead=new CancellationTokenSource();
        var token=work.Token;
        try
        {
            await _btChecking.WaitAsync(token);
            var known=_desk.PublicFilms.Concat(_desk.Samples.Cards)
                .SelectMany(f=>QualityPolicy.VerifiedGrades(f,_desk.Eligible(f)).Concat(_desk.Samples.For(f))
                    .Select(tier=>(f,tier))).ToArray();
            var rows=_desk.BtMeasurements.Where(r=>r.Fresh(DateTimeOffset.UtcNow)).ToArray();
            var tried=_btTried.ToHashSet();
            var queue=await Task.Run(()=>BtVerifiedIndex.Plan(BtTitles,known,rows)
                .Where(x=>!tried.Contains(x.Key)).ToArray(),token);
            token.ThrowIfCancellationRequested();
            int upgrades=queue.Count(x=>x.Upgrade);
            status.Text=$"已核验 {VerifiedBtMovies.Count} 部  ·  优先升级 {upgrades} 个版本\n先补 1080p 及以下长片缺少的 4K / 2K，再检查其他版本。";
            DrawerBody.Children.Add(Paragraph("只收录 60 分钟以上、音视频实际播放且分辨率和片长吻合的版本。结果保存在本机，有效期 30 天。"));
            DrawerBody.Children.Add(Paragraph(BtNotice));
            DrawerBody.Children.Add(Paragraph("只选正片并跳过附件，扫描后再缓存和试播。每项最多接收 64 MiB 节点数据，另有网络和节点发现开销。关闭面板即停止，已核验的结果保留。"));
            var actions=new WrapPanel();
            var progress=Paragraph("");
            var stop=ActionButton("停止核验",()=>work.Cancel(),"Link");
            stop.Visibility=Visibility.Collapsed;
            var completion=new TaskCompletionSource<int>(TaskCreationOptions.RunContinuationsAsynchronously);
            foreach(int count in new[]{8,32})
            {
                if(queue.Length==0 || count>8 && queue.Length<=8)break;
                int size=Math.Min(count,queue.Length);
                var run=ActionButton($"联网核验 {size} 项",()=>completion.TrySetResult(size),count==8?"Strong":"Secondary");
                run.IsEnabled=!App.BackgroundCheck;
                actions.Children.Add(run);
            }
            if(tried.Count>0)actions.Children.Add(ActionButton("重试未通过的版本",()=>{_btTried.Clear();OpenBtCheck();},"Link"));
            DrawerBody.Children.Add(actions);
            DrawerBody.Children.Add(progress);
            DrawerBody.Children.Add(stop);
            if(P.DirectVerifiedBt)
                DrawerBody.Children.Add(ActionButton("关闭已核验 BT 直接播放",()=>
                {
                    P.DirectVerifiedBt=false;
                    _desk.Save();
                    Toast("下次播放 BT 将重新确认");
                    OpenBtCheck();
                },"Link"));
            if(queue.Length==0) {progress.Text="本轮没有更多待核验的版本。";return;}
            var next=queue[0];
            progress.Text="下一项   "+Display.Join(next.Film.Title,next.Film.Year.ToString(),BtListing.Label(next.Quality));
            int limit=await completion.Task.WaitAsync(token);
            token.ThrowIfCancellationRequested();
            if(App.BackgroundCheck || InPlayer || _leaving)return;
            actions.Children.Clear();
            stop.Visibility=Visibility.Visible;
            _btChecking=RunBtCheck(queue.Take(limit).ToArray(),progress,token);
            await _btChecking;
            if(_btRead!=work || _leaving)return;
            stop.Visibility=Visibility.Collapsed;
            actions.Children.Add(ActionButton("继续核验",OpenBtCheck,"Secondary"));
            actions.Children.Add(ActionButton("查看已核实",()=>ChooseChannel("已核实"),"Link"));
        }
        catch(OperationCanceledException) when(token.IsCancellationRequested){}
        catch(Exception e){App.Log("BT check "+e.GetType().Name);status.Text="暂时无法完成核验，请稍后再试。";}
        finally {if(_btRead==work)_btRead=null;}
    }

    private async Task RunBtCheck(BtProbeTarget[] queue,TextBlock progress,CancellationToken token)
    {
        int attempts=0,matched=0,misses=0,rejected=0,unavailable=0,videoTimeouts=0;
        string lastSafety="";
        var blocked=new HashSet<string>();
        var reader=new BtDirectory(_desk.Http);
        foreach(var target in queue)
        {
            if(token.IsCancellationRequested || _leaving || InPlayer || misses>=6)break;
            using var timeout=CancellationTokenSource.CreateLinkedTokenSource(token);
            timeout.CancelAfter(TimeSpan.FromSeconds(40));
            var ct=timeout.Token;
            int index=attempts+1;
            progress.Text=$"{index} / {queue.Length}    已通过 {matched}    已拦截 {rejected}\n"+Display.Join(target.Film.Title,BtListing.Label(target.Quality));
            bool passed=false;
            var status=new BtProbeStatus();
            try
            {
                foreach(var listing in target.Listings.Where(l=>!blocked.Contains(l.Provider)))
                {
                    BtOption[] options;
                    try {options=await reader.ResolveAsync(listing.Url,listing,ct);}
                    catch(InvalidDataException e) when(e.Message.Contains("限流")){blocked.Add(listing.Provider);continue;}
                    catch(HttpRequestException){continue;}
                    var option=options.Where(o=>o.Quality==target.Quality && BtMeasurement.FingerprintOf(o.Magnet)!=null)
                        .OrderByDescending(o=>o.Seeds??0).FirstOrDefault();
                    if(option==null)continue;
                    var metadata=await ReadBtManifest(option,ct);
                    timeout.CancelAfter(TimeSpan.FromSeconds(60));
                    BtStartup? startup=null;
                    var row=await Task.Run(async ()=>
                    {
                        var root=Path.Combine(Path.GetTempPath(),"Togata","probe");
                        var stream=await TorrentPlayback.OpenProbeAsync(
                            TorrentPlayback.DirectoryMagnet(option.Magnet),root,ProbeBytes-metadata.Length,ct,status,metadata);
                        Togata.Playback.PlayerState state;
                        await using(stream)
                        {
                            state=await BtDecoder.SampleAsync(stream,ct);
                            startup=await stream.CaptureStartupAsync();
                        }
                        if(stream.SafetyRejected)throw new BtSafetyException("系统防护未放行视频分片。");
                        return BtMeasurement.Observe(listing,option,state.Width,state.Height,(int)state.Duration,DateTimeOffset.UtcNow);
                    },ct);
                    token.ThrowIfCancellationRequested();
                    if(row!=null && AddBt(row,option))
                    {
                        passed=true;matched++;
                        if(startup!=null)KeepStartup(row.Fingerprint,startup);
                    }
                    break; // at most one peer session per queue entry
                }
            }
            catch(OperationCanceledException) when(token.IsCancellationRequested){break;}
            catch(BtSafetyException e){rejected++;lastSafety=e.Message;}
            catch(OperationCanceledException) when(status.Stage=="metadata"){unavailable++;}
            catch(OperationCanceledException) when(status.Stage is "video" or "decode"){videoTimeouts++;}
            catch(Exception e){App.Log("BT sample "+e.GetType().Name);}
            _btTried.Add(target.Key);
            attempts++;
            misses=passed?0:misses+1;
            if(attempts<queue.Length && misses<6)
            {
                try {await Task.Delay(1100,token);}
                catch(OperationCanceledException){break;}
            }
        }
        progress.Text=(token.IsCancellationRequested?"已停止":misses>=6?"连续 6 项未通过，已暂停":"本轮完成")+
            $"  ·  已检查 {attempts} 项，通过 {matched} 项"+
            (unavailable>0?$"\n获取清单超时 {unavailable} 项":"")+
            (videoTimeouts>0?$"\n等待视频超时 {videoTimeouts} 项":"")+
            (rejected>0?$"\n安全检查拦截 {rejected} 项。最近一次提示为「{lastSafety}」":"");
        if(matched==0 || _leaving || InPlayer)return;
        if(_page==Page.Library)BuildList();
        else if(_page==Page.Discover){RefreshPicks();UpdateHero();BuildShelves();}
        else if(Searching)RenderResults();
    }
}
