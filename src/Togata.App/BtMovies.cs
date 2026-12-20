using Microsoft.Win32;
using System.Windows.Automation;

namespace Togata.App;

public partial class MainWindow
{
    private CancellationTokenSource? _btRead;
    private BtTitle[] BtTitles=>_desk.BtTitles;

    private void CancelBtRead()
    {
        _btRead?.Cancel();
        _btRead=null;
    }

    private Button BtRow(string heading,string detail,Action select)
    {
        var button=ActionButton("",select,"Flat");
        var panel=new StackPanel{MaxWidth=360};
        var main=Label(heading,null,true);
        main.FontWeight=FontWeights.SemiBold;
        panel.Children.Add(main);
        var second=Label(detail,"Small",true);
        second.Margin=new Thickness(0,2,0,0);
        panel.Children.Add(second);
        button.Content=panel;
        button.Height=double.NaN;
        button.MinHeight=60;
        button.HorizontalContentAlignment=HorizontalAlignment.Left;
        button.Padding=new Thickness(12,8,12,8);
        AutomationProperties.SetName(button,Display.Join(heading,detail));
        return button;
    }

    private void BtLibrary(string initial="",bool russian=false,string? selectedGrade=null,bool upgrades=false,bool recent=false)
    {
        if(_leaving)return;
        if(InPlayer)LeaveMovie();
        AbortMatch();
        ShowDrawer("BT 大片");
        var field=Input("搜索 BT 大片","搜片名、年份或 IMDb 号，也可粘贴磁力或站点链接");
        field.Text=initial;
        var bar=new WrapPanel();
        var local=ActionButton("全部站点",()=>{},"Link");
        var ru=ActionButton("只看俄站",()=>{},"Link");
        string? quality=selectedGrade;
        bool Include(BtListing l)=>(!russian || l.Provider is "Rutor" or "NNM-Club") && l.Has(quality);
        var extra=new WrapPanel();
        var improve=ActionButton("",()=>{},"Link");
        var years=ActionButton("",()=>{},"Link");
        extra.Children.Add(improve);
        extra.Children.Add(years);
        bool Listed(BtTitle t,string? grade)=> (!recent || t.Year>=2021) &&
            (upgrades?t.Upgrade(grade,russian):t.Includes(grade,russian));
        var grades=new WrapPanel();
        var buttons=new Dictionary<string,Button>();
        void SubmitBt()
        {
            string term=field.Text.Trim();
            if(term==""){Render();return;}
            if(BtDirectory.LooksLikeInput(term)){OpenBt(term);return;}
            if(!FilmSearch.IsSearchTerm(term)){Toast("请输入片名、磁力链接或支持的站点页面");return;}
            var matches=BtTitles.Where(BtTitle.Matcher(term)).Where(t=>Listed(t,quality)).ToArray();
            if(matches.Length==1)
            {
                BtVersions(matches[0],term,russian,quality:quality,upgrades:upgrades,recent:recent);
                return;
            }
            var (title,year)=FilmSearch.SplitTitle(term);
            var feature=_desk.Features.FirstOrDefault(f=>Display.Key(f.Title)==Display.Key(title) &&
                (year==0 || f.Year==year) && FilmSearch.IsSearchTerm(f.OriginalTitle));
            BtVersions(null,term,russian,feature?.OriginalTitle??title,feature?.Year??year,quality:quality,upgrades:upgrades,recent:recent);
        }
        var lookup=ActionButton("查找版本",()=>{},"Strong");
        bar.Children.Add(lookup);
        bar.Children.Add(local);
        bar.Children.Add(ru);
        DrawerBody.Children.Add(bar);
        DrawerBody.Children.Add(grades);
        DrawerBody.Children.Add(extra);
        var count=Paragraph("");
        count.Margin=new Thickness(2,14,0,8);
        DrawerBody.Children.Add(count);
        var rows=new StackPanel();
        DrawerBody.Children.Add(rows);
        void Render()
        {
            string term=field.Text.Trim();
            var matches=BtTitles.Where(BtTitle.Matcher(term)).ToArray();
            foreach(var (grade,pick) in buttons)
            {
                int n=matches.Count(t=>Listed(t,grade));
                pick.Content=(grade==""?"全部":BtListing.Label(grade))+"  "+n;
                pick.IsEnabled=grade!=(quality??"");
            }
            improve.Content=(upgrades?"✓ ":"")+"原片升级  "+matches.Count(t=>(!recent || t.Year>=2021) && t.Upgrade(quality,russian));
            years.Content=(recent?"✓ ":"")+"2021 年起";
            var items=matches.Where(t=>Listed(t,quality)).ToArray();
            local.IsEnabled=russian;
            ru.IsEnabled=!russian;
            count.Text=items.Length>0?$"{items.Length} 部  ·  画质为站点标注，开播后实测。选片只读取站点目录。":
                BtDirectory.LooksLikeInput(term)?"按回车解析链接":"片单暂无匹配。点「查找版本」联网搜索，建议用英文或俄文原名。";
            rows.Children.Clear();
            int cursor=0;
            void Next()
            {
                int end=Math.Min(cursor+24,items.Length);
                while(cursor<end)
                {
                    var title=items[cursor++];
                    var choices=title.Listings.Where(Include).ToArray();
                    string badges=string.Join(" / ",BtListing.Tiers.Where(g=>choices.Any(l=>l.Has(g))).Select(BtListing.Label));
                    string? upgrade=title.UpgradeFrom>0?$"原 {title.UpgradeFrom}p":null;
                    rows.Children.Add(BtRow(title.Title+"  ·  "+title.Year,
                        Display.Join(title.Title==title.OriginalTitle?null:title.OriginalTitle,title.Minutes>0?$"{title.Minutes} 分":null,upgrade,badges,string.Join(" + ",choices.Select(l=>l.Provider).Distinct())),
                        ()=>BtVersions(title,term,russian,quality:quality,upgrades:upgrades,recent:recent)));
                }
                if(cursor<items.Length)
                {
                    var more=ActionButton($"再看 {Math.Min(24,items.Length-cursor)} 部",()=>{},"Secondary");
                    more.Click+=(_,_)=>{rows.Children.Remove(more);Next();};
                    rows.Children.Add(more);
                }
            }
            Next();
        }
        foreach(var grade in BtListing.Tiers.Prepend(""))
        {
            var pick=ActionButton("",()=>{quality=grade==""?null:grade;Render();},"Link");
            buttons.Add(grade,pick);
            grades.Children.Add(pick);
        }
        improve.Click+=(_,_)=>{upgrades=!upgrades;Render();};
        years.Click+=(_,_)=>{recent=!recent;Render();};
        local.Click+=(_,_)=>{russian=false;Render();};
        ru.Click+=(_,_)=>{russian=true;Render();};
        field.TextChanged+=(_,_)=>Render();
        lookup.Click+=(_,_)=>SubmitBt();
        field.KeyDown+=(_,e)=>{if(e.Key==Key.Enter){e.Handled=true;SubmitBt();}};
        Render();
        if(!App.BackgroundCheck){field.Focus();field.SelectAll();}
    }

    private async void BtVersions(BtTitle? film,string back,bool russian,string? term=null,int year=0,string? page=null,string? quality=null,bool upgrades=false,bool recent=false)
    {
        if(_leaving)return;
        AbortMatch();
        ShowDrawer(film?.Title??"BT 版本");
        DrawerBody.Children.Add(ActionButton("← 返回 BT 大片",()=>BtLibrary(back,russian,quality,upgrades,recent),"Link"));
        if(film!=null)DrawerBody.Children.Add(Paragraph(Display.Join(film.OriginalTitle,film.Year.ToString(),
            film.Minutes>0?$"{film.Minutes} 分钟":null,film.UpgradeFrom>0?$"原有实测 {film.UpgradeFrom}p":null)));
        DrawerBody.Children.Add(Paragraph("以下为站点标注。种源可能失效，做种数会变化。俄语站可能包含俄语配音，开始播放后可在音轨菜单切换。"));
        using var reading=_btRead=new CancellationTokenSource();
        var token=reading.Token;
        var directory=new BtDirectory(_desk.Http);
        var seen=new HashSet<string>();
        var context=new BtRouteContext(term==null?film:null);
        var lookups=new List<Task>();
        async Task Lookup(string name,Func<Task<BtOption[]>> read,BtListing? listing=null)
        {
            var result=new StackPanel();
            DrawerBody.Children.Add(result);
            result.Children.Add(Paragraph("正在查询 "+name+"…"));
            try
            {
                var options=await read();
                if(token.IsCancellationRequested || _leaving)return;
                result.Children.Clear();
                context.Remember(options,listing);
                foreach(var option in options.Where(o=>(quality==null || o.Quality==quality) &&
                    (!upgrades || film==null || film.Upgrade(o.Quality,russian)) && seen.Add(o.Magnet)))
                    result.Children.Add(BtRow(option.Description,option.Name,()=>BtConfirm(option,context,()=>
                        BtVersions(film,back,russian,term,year,page,quality,upgrades,recent),listing)));
                if(result.Children.Count==0)result.Children.Add(Paragraph(name+" 暂无其他匹配的高清版本。"));
            }
            catch(Exception e)
            {
                if(token.IsCancellationRequested || _leaving)return;
                result.Children.Clear();
                string issue=e is InvalidDataException && e.Message.StartsWith("站点暂时限流")?e.Message:
                    e is OperationCanceledException?"查询超时。":"站点暂时不可用或页面已变更。";
                result.Children.Add(Paragraph(name+"  ·  "+issue));
            }
        }
        if(page!=null)
            lookups.Add(Lookup(BtDirectory.Host(page),()=>directory.ResolveAsync(page,null,token)));
        else if(term!=null)
        {
            lookups.Add(Lookup("Rutor",()=>directory.SearchAsync(term,year,true,token)));
            lookups.Add(Lookup("NNM-Club",()=>directory.SearchNnmAsync(term,year,token)));
            if(!russian && quality!="1440p")lookups.Add(Lookup("YTS",()=>directory.SearchAsync(term,year,false,token)));
        }
        else if(film!=null)
        {
            foreach(var item in film.Listings.Where(l=>(!russian || l.Provider is "Rutor" or "NNM-Club") && l.Has(quality)))
                lookups.Add(Lookup(item.Provider,()=>directory.ResolveAsync(item.Url,item,token),item));
            DrawerBody.Children.Add(ActionButton("搜索更多版本",()=>BtVersions(film,back,russian,film.OriginalTitle,film.Year,quality:quality,upgrades:upgrades,recent:recent),"Secondary"));
        }
        await Task.WhenAll(lookups);
        if(_btRead==reading)_btRead=null;
    }

    private void OpenBt(string input)
    {
        if(InPlayer)LeaveMovie();
        AbortMatch();
        if(BtDirectory.Host(input)!=""){BtVersions(null,"",false,page:input);return;}
        if(input.StartsWith("magnet:",StringComparison.OrdinalIgnoreCase))
        {
            if(BtDirectory.HashMagnet(input) is not {} magnet)
            {Toast("磁力链接缺少有效的 BTIH 标识。请换一个版本或打开 .torrent 文件。");return;}
            BtConfirm(new BtOption("磁力链接  ·  "+magnet[^8..],"BT","",input),new(null),OpenPanel);
            return;
        }
        if(!Path.IsPathFullyQualified(input) || input.Length<4 || !char.IsAsciiLetter(input[0]) ||
            input[1]!=':' || input.AsSpan(2).Contains(':') || !input.EndsWith(".torrent",StringComparison.OrdinalIgnoreCase) ||
            !File.Exists(input)){Toast("请选择本机磁盘上的 .torrent 文件");return;}
        BtConfirm(new BtOption(Path.GetFileNameWithoutExtension(input),"本机种子","",input),new(null),OpenPanel);
    }

    private void PickTorrent()
    {
        var picker=new OpenFileDialog{Title="打开 BT 种子",Filter="BT 种子|*.torrent",Multiselect=false};
        if(picker.ShowDialog(this)==true)OpenBt(picker.FileName);
    }

    private void BtConfirm(BtOption option,BtRouteContext context,Action back,BtListing? listing=null)
    {
        ShowDrawer("BT 播放");
        var film=context.Title;
        AddHeading(film?.Title??option.Name);
        if(film!=null)DrawerBody.Children.Add(Paragraph(option.Name));
        DrawerBody.Children.Add(Paragraph(option.Description));
        DrawerBody.Children.Add(Paragraph("点「开始 BT 播放」后会连接公开 P2P 网络，目录资源还会使用公共 Tracker。其他节点可见你的 IP，播放时可能上传已收到的分片。只播放有权分享的内容。"));
        DrawerBody.Children.Add(Paragraph("只选正片，跳过样片和附件。安全检查通过后才会缓存和播放视频分片。临时文件可能占用整片大小的磁盘空间，退出播放时清理。本次不会写入想看或播放历史。"));
        var actions=new WrapPanel();
        actions.Children.Add(ActionButton("开始 BT 播放",()=>StartBt(option,context,listing),"Strong"));
        actions.Children.Add(ActionButton("返回",back,"Link"));
        DrawerBody.Children.Add(actions);
    }

    internal void StartBt(BtOption option,BtRouteContext context,BtListing? listing,bool replace=false)
    {
        if(_leaving || InPlayer!=replace || App.BackgroundCheck)return;
        var film=context.Title;
        string id="bt:"+Guid.NewGuid().ToString("N");
        string input=option.Provider is "Rutor" or "NNM-Club" or "YTS"
            ?Togata.Torrent.TorrentPlayback.DirectoryMagnet(option.Magnet):option.Magnet;
        var source=new MovieSource {Url=id,Label=option.Description,TorrentInput=input,TorrentOption=option.Provider is "Rutor" or "NNM-Club" or "YTS"?option:null};
        var movie=new Film {Title=film?.Title??Display.Limit(option.Name,120),Id=id,OriginalTitle=film?.OriginalTitle??"",
            Year=film?.Year??0,Origin=Origin.Personal,Sources=[source]};
        _btViewing=listing==null?null:(id,listing,option);
        Play(movie,source,btRoutes:context);
    }
}
