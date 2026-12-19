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
        var indexed=_desk.DefaultRules.MaxBy(r=>_desk.Finder.Sites.Count(r));
        var recommended=_desk.DefaultRules.Take(2)
            .Concat(indexed!=null && _desk.Finder.Sites.Count(indexed)>0 ? [indexed] : _desk.DefaultRules.Skip(2).Take(1))
            .Select(r=>r.Id).Distinct().ToArray();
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
        DrawerBody.Children.Add(Paragraph("同时搜索所选站点，合并同年同名电影，播放前核对画质。"));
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
        foreach(var r in rules.Where(r=>r!=Catalog.Nasa))
        {
            int count=_desk.Finder.Sites.Count(r);
            var info=_desk.Status.GetValueOrDefault(r.Name) ?? (count>0 ? $"{count} 部已编目" : r.DirectoryOnly?"目录不可用":"");
            AddSite(r.Id,r.Name,Display.Join(new Uri(r.Url).IdnHost,info));
        }
        AddHeading("开放电影");
        AddSite(archive,"互联网档案馆","archive.org   ·   搜索公版长片");
        if (_desk.NasaCount>0) AddSite(Catalog.Nasa.Id,Catalog.Nasa.Name,$"science.nasa.gov   ·   {_desk.NasaCount} 部 4K 科教短片   ·   英文 CC");
        DrawerBody.Children.Add(Paragraph("实时站点按片名搜索，已编目站点只接收匹配的影片编号。随附片库始终可搜。可在设置中添加自己的站点。"));
        Refresh();
    }

    private void ApplySources(IEnumerable<string> ids,bool archive)
    {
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
    }
}
