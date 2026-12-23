using System.Windows.Media.Animation;

namespace Togata.App;

public partial class MainWindow
{
    private int _slot;
    private readonly WatchlistDraw _watchDraw=new();

    private void ShowDraw()
    {
        _slot=0;
        Roll();
    }

    private void Roll()=>Roll(default);
    private async void Roll(Vector direction)
    {
        AbortMatch();
        ShowDrawer("随机放映");
        if(P.Watchlist.Count==0)
        {
            AddHeading("想看里还没有影片");
            DrawerBody.Children.Add(Paragraph("在影片详情里点「加入想看」，下次就能从这里抽一部。"));
            DrawerBody.Children.Add(ActionButton("去片库选片",()=>ChooseChannel(DefaultChannel),"Strong"));
            return;
        }

        var heading=Label($"从想看中抽一部    ·    共 {P.Watchlist.Count} 部","Small");
        heading.Margin=new(0,4,0,9);
        DrawerBody.Children.Add(heading);
        var line=new WrapPanel {Margin=new(-9,0,0,17)};
        int current=-1;
        foreach(var (minutes,text) in new[]{(0,"时长不限"),(30,"30 分钟"),(60,"60 分钟"),(90,"90 分钟"),(120,"两小时")})
        {
            int index=line.Children.Count;
            if(_slot==minutes)current=index;
            line.Children.Add(TextTab(text,()=>
            {
                _slot=minutes;
                Roll(BrowseMotion.Between(line,current,index));
            },_slot==minutes));
        }
        DrawerBody.Children.Add(line);
        var result=new StackPanel();
        DrawerBody.Children.Add(result);
        BrowseMotion.FollowTab(result,direction);

        var online=HasOnline;
        var available=Filtered(P.Watchlist).Where(m=>BtWatchlist.IsBookmark(m) || (m.Indexed?online:_desk.Eligible(m).Any()))
            .Select(m=>m.Identity).ToHashSet();
        var (saved,count)=_watchDraw.Next(P,_slot,m=>available.Contains(m.Identity),Random.Shared);
        if(saved==null)
        {
            if(available.Count>0)
            {
                result.Children.Add(Paragraph("没有能在这段时间里看完的影片。"));
                result.Children.Add(ActionButton("不限时长再抽",ShowDraw,"Strong"));
            }
            else if(P.QualityLocked)
            {
                result.Children.Add(Paragraph($"想看里暂无可用的 {P.Quality.Title()} 影片。可以在「画质」里选自动后再试。"));
                result.Children.Add(ActionButton("查看画质",ShowQuality,"Strong"));
            }
            else
            {
                result.Children.Add(Paragraph("想看里的影片暂时没有可用线路。可以检查片源，或添加其他影片。"));
                result.Children.Add(ActionButton("选择片源",ChooseSources,"Strong"));
            }
            return;
        }
        var f=_desk.Grades.Current(saved);
        heading.Text=$"来自我的想看    ·    {count} 部可抽";
        var wide=f.Backdrop.Length>0;
        var art=new Border {Height=wide?225:265, CornerRadius=new(3),Background=BrushOf("Raised"),Margin=new(0,0,0,17)};
        if(!wide) { art.Width=183;art.HorizontalAlignment=HorizontalAlignment.Left; }
        art.Child=CoverGrades(f);
        result.Children.Add(art);
        var title=Label(f.Title,"Heading",true);
        title.FontFamily=EditorialFace;
        title.FontWeight=FontWeights.Bold;
        title.FontSize=26;
        title.LineHeight=37;
        result.Children.Add(title);
        var meta=Paragraph(f.Meta);
        meta.Margin=new(0,9,0,12);
        result.Children.Add(meta);
        if (f.Description.Length>0)
        {
            var synopsis=Paragraph(f.Description);
            synopsis.MaxHeight=97;
            result.Children.Add(synopsis);
        }
        int left=Showtime.Left(f,P);
        if(left>0)
        {
            var time=Label($"现在开始，约 {DateTime.Now.AddSeconds(left):HH:mm} 看完");
            time.Foreground=BrushOf("Accent");time.Margin=new(0,0,0,20);
            result.Children.Add(time);
        }
        var row=new WrapPanel();
        row.Children.Add(ActionButton(P.Find(f)?.Resume>0?"继续播放":"立即播放",()=>Play(f),"Strong"));
        if(count>1)
        {
            var another=ActionButton("再抽一部",Roll,"Secondary");
            another.Margin=new(9,0,0,0);
            row.Children.Add(another);
        }
        row.Children.Add(ActionButton("我的想看",()=>Navigate(Page.Saved),"Link"));
        result.Children.Add(row);
        if(f.Indexed) FocusIndex(f,840); else _desk.Warm(f,400);
        var still=await _desk.Pictures.Get(wide?f.Backdrop:f.Poster,wide?1024:440);
        if(still!=null && DrawerBody.Children.Contains(result))
        {
            art.Background=new ImageBrush(still){Stretch=Stretch.UniformToFill};
            if(SystemParameters.ClientAreaAnimation) art.BeginAnimation(OpacityProperty,new DoubleAnimation(.2,1,TimeSpan.FromMilliseconds(160)));
        }
    }
}
