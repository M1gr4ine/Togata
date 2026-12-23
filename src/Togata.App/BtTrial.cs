namespace Togata.App;

public partial class MainWindow
{
    // Surface a missing rendition directly on the original film. Rendering this
    // section only looks at the bundled catalogue and cannot start a lookup.
    private async void BtTrialButtons(Film film,IReadOnlyList<MovieSource> routes)
    {
        var missing=new[]{"2160p","1440p"}.Where(q=>!routes.Any(r=>r.KnownSize && r.Rank+"p"==q)
            && !_desk.Samples.For(film).Any(t=>t+"p"==q)).ToArray();
        if(missing.Length==0)return;
        var panel=new StackPanel();
        DrawerBody.Children.Add(panel);
        try
        {
            var index = await _desk.BtIndexAsync;
            var title = await Task.Run(() => index.UpgradeFor(film));
            if(title == null || _leaving || !ReferenceEquals(film,_detail) ||
                !DrawerBody.Children.Contains(panel))return;
            var targets=missing.Where(q=>title.Includes(q)).ToArray();
            if(targets.Length==0)return;
            var actions=new WrapPanel();
            panel.Children.Add(Paragraph("BT 待测  ·  画质为站点标称，成功播放后按实测结果入库。"+BtNotice));
            foreach(string quality in targets)
            {
                var target=new BtProbeTarget(title,quality,true);
                actions.Children.Add(ActionButton("联网试播 "+BtListing.Label(quality),()=>TrialBt(film,target),"Secondary"));
            }
            panel.Children.Add(actions);
        }
        catch(Exception e){App.Log("BT candidate "+e.GetType().Name);}
    }

    private async void TrialBt(Film film,BtProbeTarget target)
    {
        if(_leaving || App.BackgroundCheck || InPlayer)return;
        AbortMatch();
        ShowDrawer("BT 试播  ·  "+BtListing.Label(target.Quality));
        var status=Paragraph("正在查找《"+film.Title+"》的同版片源…");
        DrawerBody.Children.Add(status);
        DrawerBody.Children.Add(ActionButton("返回详情",()=>ReturnToDrawer(()=>Details(film,noMatch:true)),"Link"));
        using var work=_btRead=new CancellationTokenSource(TimeSpan.FromSeconds(20));
        var ct=work.Token;
        try
        {
            var directory=new BtDirectory(_desk.Http);
            foreach(var listing in target.Listings)
            {
                BtOption[] options;
                try {options=await directory.ResolveAsync(listing.Url,listing,ct);}
                catch(OperationCanceledException) when(!ct.IsCancellationRequested){continue;}
                catch(Exception e) when(e is InvalidDataException or HttpRequestException){continue;}
                ct.ThrowIfCancellationRequested();
                var option=options.Where(o=>o.Quality==target.Quality).OrderByDescending(o=>o.Seeds??0).FirstOrDefault();
                if(option==null)continue;
                var context=new BtRouteContext(target.Film,film);
                context.Remember(options,listing);
                StartBt(option,context,listing);
                return;
            }
            status.Text="该版本暂时没有可用的入口，可返回详情选择其他线路。";
        }
        catch(OperationCanceledException){status.Text="查询超时，请稍后再试。";}
        catch(Exception e){App.Log("BT trial "+e.GetType().Name);status.Text="站点暂时无法连接。";}
        finally {if(_btRead==work)_btRead=null;}
    }
}
