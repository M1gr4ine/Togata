using System.Windows.Media.Animation;

namespace Togata.App;

public partial class MainWindow
{
    private int _slot=120;
    private readonly HashSet<string> _dealt=[];
    private void DrawFilm(object sender,RoutedEventArgs e) => ShowDraw();
    private void ShowDraw()
    {
        _dealt.Clear();
        AbortMatch();
        Roll();
    }
    private async void Roll()
    {
        AbortMatch();
        ShowDrawer("帮我挑一部");
        var heading=Label("你有多长时间？","Small");
        heading.Margin=new(0,4,0,9);
        DrawerBody.Children.Add(heading);
        var line=new WrapPanel {Margin=new(-9,0,0,17)};
        foreach(var (minutes,text) in new[]{(30,"30 分钟"),(60,"60 分钟"),(90,"90 分钟"),(120,"两小时"),(0,"都行")})
            line.Children.Add(TextTab(text,()=>{_slot=minutes;_dealt.Clear();Roll();},_slot==minutes));
        DrawerBody.Children.Add(line);
        bool online=HasOnline;
        var options=Filtered(_desk.PublicFilms.Concat(P.Watchlist.Where(Catalog.Browseable).Where(f=>f.Indexed?online:_desk.Sources(f).Count>0))
            .Concat(HasFeatures?_desk.Features:[]).Concat(RecentGrades)).DistinctBy(movie=>movie.Identity).ToList();
        var f=Showtime.Pick(options,P,_slot,_dealt,Random.Shared);
        if(f==null)
        {
            _dealt.Clear();
            f=Showtime.Pick(options,P,_slot,_dealt,Random.Shared);
        }
        if(f==null)
        {
            DrawerBody.Children.Add(Paragraph("这个时段里暂时没有合适的影片。"));
            return;
        }
        _dealt.Add(f.Identity);
        var wide=f.Backdrop.Length>0;
        var art=new Border {Height=wide?225:265, CornerRadius=new(_skin.Art),Background=BrushOf("Raised"),Margin=new(0,0,0,17)};
        if(!wide) { art.Width=183;art.HorizontalAlignment=HorizontalAlignment.Left; }
        art.Child=CoverGrades(f);
        DrawerBody.Children.Add(art);
        var title=Label(f.Title,"Heading",true);
        title.FontFamily=DisplayFace(_skin);
        if(!Material) title.FontWeight=FontWeights.Normal;
        title.FontSize=26;
        title.LineHeight=37;
        DrawerBody.Children.Add(title);
        var meta=Paragraph(f.Meta);
        meta.Margin=new(0,9,0,12);
        DrawerBody.Children.Add(meta);
        if (f.Description.Length>0)
        {
            var synopsis=Paragraph(f.Description);
            synopsis.MaxHeight=97;
            DrawerBody.Children.Add(synopsis);
        }
        int left=Showtime.Left(f,P);
        if(left>0)
        {
            var time=Label($"现在开始，约 {DateTime.Now.AddSeconds(left):HH:mm} 看完");
            time.Foreground=BrushOf("Accent");time.Margin=new(0,0,0,20);
            DrawerBody.Children.Add(time);
        }
        var row=new WrapPanel();
        row.Children.Add(ActionButton(P.Find(f)?.Resume>0?"继续播放":"立即播放",()=>Play(f),"Strong"));
        var another=ActionButton("再挑一部",Roll,"Secondary");
        another.Margin=new(9,0,0,0);
        row.Children.Add(another);
        var save=ActionButton(P.IsSaved(f)?"移出想看":"＋  想看",()=>{},"Link");
        save.Click+=(_,_)=>{ToggleSaved(f);save.Content=P.IsSaved(f)?"移出想看":"＋  想看";};
        row.Children.Add(save);
        DrawerBody.Children.Add(row);
        if(f.Indexed) FocusIndex(f,840); else _desk.Warm(f,400);
        var still=await _desk.Pictures.Get(wide?f.Backdrop:f.Poster,wide?1024:440);
        if(still!=null && art.Parent!=null)
        {
            art.Background=new ImageBrush(still){Stretch=Stretch.UniformToFill};
            art.BeginAnimation(OpacityProperty,new DoubleAnimation(.2,1,TimeSpan.FromMilliseconds(160)));
        }
    }
}
