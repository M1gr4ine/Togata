using System.Windows.Automation;

namespace Togata.App;

public partial class MainWindow
{
    private Button SourcesButton()
    {
        var count=_desk.SiteCount;
        var button=ActionButton(count==0?"选择片源":$"片源   ·   {count}",ChooseSources,"Secondary");
        AutomationProperties.SetName(button,$"选择片源，已选 {count} 个");
        return button;
    }

    private void ChooseSources()
    {
        const string archive=Catalog.ArchiveSearch;
        var first=P.SelectedSites==null;
        var rules=_desk.AllRules.ToArray();
        var recommended=_desk.DefaultRules.Where(r=>r.Recommended && (!r.DirectoryOnly || _desk.Finder.Sites.Count(r)>0))
            .Select(r=>r.Id).ToArray();
        if (recommended.Length==0) recommended=_desk.DefaultRules.Where(r=>!r.DirectoryOnly).Take(3).Select(r=>r.Id).ToArray();
        HashSet<string> selection;
        if (!first) selection=new(P.SelectedSites!);
        else if (_desk.Store.LoadedExisting)
        {
            // Legacy profiles predate the optional stations. Do not silently opt them in.
            selection=P.Online ? _desk.DefaultRules.Take(7).Concat(P.Custom)
                .Where(r=>!P.Disabled.Contains(r.Id)).Select(r=>r.Id).ToHashSet() : [];
        }
        else selection=new(recommended);
        selection.IntersectWith(rules.Select(r=>r.Id));
        if (P.UseArchive && (!first || _desk.Store.LoadedExisting)) selection.Add(archive);
        ShowDrawer(first?"先选几个片源":"选择片源");
        DrawerBody.Children.Add(Paragraph("推荐组合同时查非凡、魔都和芒果，并合并索尼、闪电、鸭鸭的电影目录。播放前会核对画质。"));
        var choices=new List<(string Key,Button Row,LineIcon Mark,string Name)>();
        var footer=new StackPanel{Margin=new(30,10,30,24)};
        var save=ActionButton("",()=>ApplySources(selection,selection.Contains(archive)),"Strong");
        save.Height=48; save.HorizontalAlignment=HorizontalAlignment.Stretch;
        footer.Children.Add(save);
        DrawerActions.Content=footer;
        void Refresh()
        {
            foreach(var (key,row,mark,name) in choices)
            {
                bool on=selection.Contains(key);
                mark.Visibility=on?Visibility.Visible:Visibility.Hidden;
                if(on) { row.Background=BrushOf("Raised");row.Foreground=BrushOf("Accent"); }
                else {row.ClearValue(BackgroundProperty);row.ClearValue(ForegroundProperty);}
                AutomationProperties.SetName(row,name+(on?"，已选":"，未选"));
            }
            save.Content=selection.Count==0?"只用随附片库":$"{(first?"开始使用":"保存选择")}    ·    {selection.Count} 个来源";
        }
        void Set(IEnumerable<string> ids)
        {
            selection.Clear();selection.UnionWith(ids);Refresh();
        }
        var presets=new StackPanel{Orientation=Orientation.Horizontal,Margin=new(-6,0,0,10)};
        presets.Children.Add(ActionButton("推荐",()=>Set(recommended),"Link"));
        if (_desk.ForeignRules.Any())
            presets.Children.Add(ActionButton("加上外网",()=>Set(selection.Concat(_desk.ForeignRules.Select(r=>r.Id)).ToArray()),"Link"));
        presets.Children.Add(ActionButton("全选",()=>Set(choices.Select(c=>c.Key)),"Link"));
        presets.Children.Add(ActionButton("清空",()=>Set([]),"Link"));
        DrawerBody.Children.Add(presets);
        void AddSite(string key,string name,string description)
        {
            var row=ActionButton("",()=>{if (!selection.Remove(key)) selection.Add(key);Refresh();},"Flat");
            row.HorizontalContentAlignment=HorizontalAlignment.Stretch;
            row.Height=62; row.Padding=new(14,0,16,0);row.Margin=new(0,0,0,4);
            var content=new DockPanel();
            var mark=new LineIcon("check",20){VerticalAlignment=VerticalAlignment.Center};
            DockPanel.SetDock(mark,Dock.Right); content.Children.Add(mark);
            var words=new StackPanel{VerticalAlignment=VerticalAlignment.Center,Margin=new(0,0,12,0)};
            var title=Label(name);title.FontSize=15;title.FontWeight=FontWeights.SemiBold;
            title.TextTrimming=TextTrimming.CharacterEllipsis;
            var detail=Label(description,"Small");detail.TextTrimming=TextTrimming.CharacterEllipsis;
            detail.Margin=new(0,2,0,0);
            words.Children.Add(title);words.Children.Add(detail);content.Children.Add(words);
            row.Content=content;row.ToolTip=Display.Join(name,description);
            choices.Add((key,row,mark,name));DrawerBody.Children.Add(row);
        }
        AddHeading("国内与自定义片源");
        foreach(var r in rules.Except(_desk.ForeignRules))
        {
            int count=_desk.Finder.Sites.Count(r);
            var info=_desk.Status.GetValueOrDefault(r.Name) ?? (count>0 ? $"{count:N0} 部已编目" :
                r.DirectoryOnly?"目录不可用":r.FeatureOnly?"60 分钟以上":"");
            AddSite(r.Id,r.Name,Display.Join(new Uri(r.Url).IdnHost,info));
        }
        AddHeading("外网");
        foreach(var site in _desk.ForeignRules)
            AddSite(site.Id,site.Name,Display.Join(site==Catalog.Recent?"多站合辑":new Uri(site.Url).Host,$"{_desk.Count(site)} 部",site==Catalog.Recent?"4K / 2K · 含无字幕版":"英文字幕"));
        AddSite(archive,"互联网档案馆 · 搜索","archive.org   ·   搜索公版长片");
        DrawerBody.Children.Add(Paragraph("片库里的「外网」按视频来源整理，包含档案馆和维基共享资源的随附片目。可按站点和字幕筛选，影片不限出品地区。"));
        DrawerBody.Children.Add(Paragraph("选中后在片库浏览。会按所选片源更新已测画质。开启片头预热后，新站点会抽测少量影片。"));
        AddHeading("外网 · 官网播放");
        DrawerBody.Children.Add(ActionButton("国家地理 · 免费专区  ↗",()=>OpenWebsite("https://www.nationalgeographic.com/tv/browse/watch-free"),"Link"));
        DrawerBody.Children.Add(ActionButton("莫斯科电影制片厂 · 英语频道  ↗",()=>OpenWebsite("https://www.youtube.com/@Mosfilm_eng"),"Link"));
        DrawerBody.Children.Add(Paragraph("用浏览器打开。字幕、画质和地区限制以官网为准，不计入本机片单。"));
        Refresh();
    }

    private void ApplySources(IEnumerable<string> ids,bool archive)
    {
        StopGradeCheck();
        _gradeOffset=0;
        var query=_query;
        _delay.Stop(); StopSearch(); StopCatalog(); AbortMatch();
        _desk.CancelWarm();_desk.Finder.Reset();_desk.Index.Reset();
        _onlinePages.Clear();_catalogPage.Clear();_desk.Status.Clear();
        P.ChooseSites(_desk.OfferedRules,ids,archive);
        _desk.RefreshStations();
        _desk.Pictures.CancelPending();
        _desk.Save();
        HideDrawer();
        if (Searching && query.Length>0) BeginSearch(query,true);
        else if (Searching) SearchLanding();
        else Navigate(_page);
        StartGradeCheck();
    }
}
