using System.Windows.Automation;
using System.Windows.Data;
using System.Windows.Media;
using System.Windows.Controls;
using System.Windows;

namespace Togata.App;

public partial class MainWindow
{
    private Grid? _weekendTop, _weekendBottom;
    private TextBlock? _weekendTitle, _weekendMeta, _weekendAction;
    private Button? _weekendSave, _weekendOpenSaved, _weekendPlay, _weekendDetails;
    private TextBlock? _weekendSavedCount;
    private Grid? _weekendSavedCollage;
    private string _weekendSavedSignature="";
    private StackPanel? _weekendDots;
    private const string WeekendInk="#20332B", WeekendGreen="#275641";

    private static TextBlock WeekendText(string value,double size,string color,bool bold=false) => new()
    {
        Text=value, FontSize=size, Foreground=Paint(color), FontWeight=bold?FontWeights.Bold:FontWeights.Normal,
        TextTrimming=TextTrimming.CharacterEllipsis, VerticalAlignment=VerticalAlignment.Center
    };

    private Button WeekendButton(string text,Action click,string background,string foreground,double radius=22)
    {
        var button=ActionButton("",click,"Flat");
        button.Background=Brushes.Transparent;
        button.Foreground=Paint(foreground);
        var row=new StackPanel {Orientation=Orientation.Horizontal,HorizontalAlignment=HorizontalAlignment.Center};
        if(text.StartsWith("▶  ",StringComparison.Ordinal))
        {
            row.Children.Add(new LineIcon("play",14){Foreground=Paint(foreground),Margin=new Thickness(0,0,7,0)});
            text=text[3..];
        }
        AutomationProperties.SetName(button,text);
        row.Children.Add(WeekendText(text,14,foreground,true));
        button.Content=new Border
        {
            Background=Paint(background),CornerRadius=new CornerRadius(radius),Padding=new Thickness(17,10,17,10),Child=row
        };
        return button;
    }

    private static Border WeekendCard(string color) => new()
    {
        Background=Paint(color), CornerRadius=new CornerRadius(25), ClipToBounds=true
    };

    private void BuildWeekendHome()
    {
        FormaHome.Children.Clear();
        _weekendTop=new Grid { Margin=new Thickness(0,12,0,16) };
        _weekendTop.ColumnDefinitions.Add(new ColumnDefinition{Width=new GridLength(2.45,GridUnitType.Star)});
        _weekendTop.ColumnDefinitions.Add(new ColumnDefinition{Width=new GridLength(1,GridUnitType.Star)});
        _weekendTop.ColumnDefinitions.Add(new ColumnDefinition{Width=new GridLength(1,GridUnitType.Star)});

        var hero=WeekendCard("#132D28");
        hero.Margin=new Thickness(0,0,16,0);
        var heroGrid=new Grid();
        heroGrid.SizeChanged+=(_,e)=>heroGrid.Clip=new RectangleGeometry(new Rect(e.NewSize),25,25);
        foreach(var source in new[]{PreviousHero,HeroImage})
        {
            var image=new ImageBrush { Stretch=Stretch.UniformToFill };
            BindingOperations.SetBinding(image,ImageBrush.ImageSourceProperty,new Binding(nameof(Image.Source)){Source=source});
            var layer=new Border{Background=image,IsHitTestVisible=false};
            layer.SetBinding(OpacityProperty,new Binding(nameof(Opacity)){Source=source});
            heroGrid.Children.Add(layer);
        }
        heroGrid.Children.Add(new Border{Background=ShadeGradient(true,(0,"#28101F1A"),(.45,"#20101F1A"),(1,"#E5101F1A"))});
        var content=new Grid {Margin=new Thickness(25,22,25,22)};
        content.RowDefinitions.Add(new RowDefinition{Height=GridLength.Auto});
        content.RowDefinitions.Add(new RowDefinition());
        content.RowDefinitions.Add(new RowDefinition{Height=GridLength.Auto});
        var badge=new Border{HorizontalAlignment=HorizontalAlignment.Left,CornerRadius=new CornerRadius(18),
            Background=Paint("#F4F7EE"),Padding=new Thickness(13,7,13,7),
            Child=WeekendText("今日推荐",13,WeekendGreen,true)};
        content.Children.Add(badge);
        _weekendSave=WeekendButton("",()=>{if(_focus.Count>0)ToggleSaved(HeroMovie);},"#AA173C2C","#FFFFFF",22);
        ((Border)_weekendSave.Content).Padding=new Thickness(12);
        ((Border)_weekendSave.Content).Child=new LineIcon("saved",20){Foreground=Brushes.White};
        _weekendSave.HorizontalAlignment=HorizontalAlignment.Right;
        _weekendSave.ToolTip="加入或移出想看";
        content.Children.Add(_weekendSave);
        var info=new StackPanel{VerticalAlignment=VerticalAlignment.Bottom};
        Grid.SetRow(info,1);
        _weekendTitle=WeekendText("",32,"#FFFFFF",true);
        _weekendMeta=WeekendText("",14,"#FFFFFF");
        _weekendMeta.Margin=new Thickness(1,7,0,17);
        info.Children.Add(_weekendTitle);info.Children.Add(_weekendMeta);
        content.Children.Add(info);
        var actions=new Grid();
        actions.ColumnDefinitions.Add(new ColumnDefinition{Width=GridLength.Auto});
        actions.ColumnDefinitions.Add(new ColumnDefinition{Width=GridLength.Auto});
        actions.ColumnDefinitions.Add(new ColumnDefinition());
        var play=_weekendPlay=WeekendButton("▶  立即播放",()=>{if(_focus.Count>0)Play(HeroMovie);},"#FFFFFF","#17251F");
        _weekendAction=((StackPanel)((Border)play.Content).Child).Children.OfType<TextBlock>().First();
        actions.Children.Add(play);
        var details=_weekendDetails=WeekendButton("详情",()=>{if(_focus.Count>0)Details(HeroMovie);},"#774B5D54","#FFFFFF");
        details.Margin=new Thickness(9,0,0,0);Grid.SetColumn(details,1);actions.Children.Add(details);
        _weekendDots=new StackPanel {Orientation=Orientation.Horizontal,HorizontalAlignment=HorizontalAlignment.Right,
            VerticalAlignment=VerticalAlignment.Bottom};
        Grid.SetColumn(_weekendDots,2);actions.Children.Add(_weekendDots);
        Grid.SetRow(actions,2);content.Children.Add(actions);
        heroGrid.Children.Add(content);hero.Child=heroGrid;_weekendTop.Children.Add(hero);

        var pick=WeekendCard("#FFDE7A");pick.Margin=new Thickness(0,0,16,0);
        var pickGrid=new Grid {Margin=new Thickness(21)};
        pickGrid.RowDefinitions.Add(new RowDefinition{Height=GridLength.Auto});
        pickGrid.RowDefinitions.Add(new RowDefinition());
        pickGrid.RowDefinitions.Add(new RowDefinition{Height=GridLength.Auto});
        var pickHeader=new StackPanel();
        pickHeader.Children.Add(WeekendText("随机放映",22,"#1D2520",true));
        var sub=WeekendText("从想看抽一部",13,"#725B2B");sub.Margin=new Thickness(0,8,0,0);pickHeader.Children.Add(sub);
        pickGrid.Children.Add(pickHeader);
        // Draw the ticket in WPF so its face and cutouts are consistent on every system.
        var ticket=new Viewbox{MaxWidth=172,MaxHeight=104,Margin=new Thickness(4,9,4,9),HorizontalAlignment=HorizontalAlignment.Center,
            VerticalAlignment=VerticalAlignment.Center,RenderTransformOrigin=new Point(.5,.5),
            RenderTransform=new RotateTransform(-10)};
        var ticketArt=new Canvas{Width=160,Height=88};
        var paper=new System.Windows.Shapes.Path
        {
            Data=Geometry.Parse("M12,4 L148,4 Q154,4 154,10 L154,27 A8,8 0 0 0 154,43 L154,76 Q154,82 148,82 L12,82 Q6,82 6,76 L6,60 A8,8 0 0 0 6,44 L6,10 Q6,4 12,4 Z"),
            Fill=Paint("#FFF8DE"),Stroke=Paint("#202923"),StrokeThickness=3,StrokeLineJoin=PenLineJoin.Round
        };
        ticketArt.Children.Add(paper);
        var divider=new System.Windows.Shapes.Line{X1=119,Y1=9,X2=119,Y2=77,Stroke=Paint("#202923"),StrokeThickness=1.5,
            StrokeDashArray=new DoubleCollection{3,3}};
        ticketArt.Children.Add(divider);
        void Dot(double x,double y,double w,double h,string fill)
        {
            var dot=new System.Windows.Shapes.Ellipse{Width=w,Height=h,Fill=Paint(fill)};
            Canvas.SetLeft(dot,x);Canvas.SetTop(dot,y);ticketArt.Children.Add(dot);
        }
        Dot(36,27,11,12,"#202923");Dot(76,27,11,12,"#202923");
        Dot(39,29,3,3,"#FFFFFF");Dot(79,29,3,3,"#FFFFFF");
        Dot(24,47,11,5,"#FF916C");Dot(93,47,11,5,"#FF916C");
        ticketArt.Children.Add(new System.Windows.Shapes.Path{Data=Geometry.Parse("M47,50 Q61,66 77,50"),
            Stroke=Paint("#202923"),StrokeThickness=3,StrokeStartLineCap=PenLineCap.Round,StrokeEndLineCap=PenLineCap.Round});
        for(int i=0;i<5;i++)
        {
            var bar=new System.Windows.Shapes.Line{X1=128,Y1=27+i*6,X2=143-(i%2)*4,Y2=27+i*6,
                Stroke=Paint("#202923"),StrokeThickness=i%2==0?2:1};
            ticketArt.Children.Add(bar);
        }
        ticket.Child=ticketArt;
        Grid.SetRow(ticket,1);pickGrid.Children.Add(ticket);
        var draw=WeekendButton("▶  抽一部",ShowDraw,"#222A22","#FFFFFF");
        AutomationProperties.SetName(draw,"随机放映");
        draw.ToolTip="从想看抽一部    Ctrl + R";
        draw.HorizontalContentAlignment=HorizontalAlignment.Stretch;
        Grid.SetRow(draw,2);pickGrid.Children.Add(draw);
        pick.Child=pickGrid;Grid.SetColumn(pick,1);_weekendTop.Children.Add(pick);

        var saved=WeekendCard("#E3DCF7");
        var savedGrid=new Grid{Margin=new Thickness(21)};
        var savedStack=new StackPanel();
        savedStack.Children.Add(WeekendText("我的想看  ↗",22,"#292632",true));
        _weekendSavedCount=WeekendText("",13,"#675879");_weekendSavedCount.Margin=new Thickness(0,8,0,0);
        savedStack.Children.Add(_weekendSavedCount);savedGrid.Children.Add(savedStack);
        var collage=new Grid{Margin=new Thickness(0,70,0,12),HorizontalAlignment=HorizontalAlignment.Stretch};
        _weekendSavedCollage=collage;
        _weekendSavedSignature="";
        savedGrid.Children.Add(collage);
        var openSaved=ActionButton("",()=>Navigate(Page.Saved),"Flat");openSaved.Background=Brushes.Transparent;
        openSaved.Content=savedGrid;openSaved.HorizontalContentAlignment=HorizontalAlignment.Stretch;
        openSaved.VerticalContentAlignment=VerticalAlignment.Stretch;
        _weekendOpenSaved=openSaved;
        saved.Child=openSaved;Grid.SetColumn(saved,2);_weekendTop.Children.Add(saved);
        FormaHome.Children.Add(_weekendTop);

        _weekendBottom=new Grid{Margin=new Thickness(0,0,0,20)};
        _weekendBottom.ColumnDefinitions.Add(new ColumnDefinition{Width=new GridLength(1.6,GridUnitType.Star)});
        _weekendBottom.ColumnDefinitions.Add(new ColumnDefinition{Width=new GridLength(1,GridUnitType.Star)});
        var history=WeekendCard("#FFFFFF");
        history.BorderThickness=new Thickness(1);history.BorderBrush=Paint("#E7E8DF");
        history.Margin=new Thickness(0,0,16,0);
        var historyGrid=new Grid{Margin=new Thickness(22,18,22,15)};
        historyGrid.RowDefinitions.Add(new RowDefinition{Height=GridLength.Auto});
        historyGrid.RowDefinitions.Add(new RowDefinition());
        var historyHead=new DockPanel();
        var all=WeekendButton("全部历史",()=>Navigate(Page.History),"#EEF2ED",WeekendGreen);
        DockPanel.SetDock(all,Dock.Right);historyHead.Children.Add(all);
        historyHead.Children.Add(WeekendText("继续观看",22,WeekendInk,true));historyGrid.Children.Add(historyHead);
        var historyRows=new StackPanel{Margin=new Thickness(0,8,0,0)};
        Grid.SetRow(historyRows,1);historyGrid.Children.Add(historyRows);
        var entries=P.History.Where(h=>h.Resume>0 && Catalog.Browseable(h.Movie)).Where(h=>Filtered(new[]{h.Movie}).Any()).Take(3).ToArray();
        if(entries.Length==0)
        {
            var empty=WeekendText("观看过的影片会出现在这里",14,"#6D7C72");empty.Margin=new Thickness(0,24,0,0);
            historyRows.Children.Add(empty);
        }
        foreach(var item in entries)
        {
            var movie=item.Movie;
            var row=ActionButton("",()=>Play(movie),"Flat");
            row.Background=Brushes.Transparent;row.HorizontalContentAlignment=HorizontalAlignment.Stretch;
            row.Height=68;row.ToolTip="继续播放 "+movie.Title;
            AutomationProperties.SetName(row,"继续播放 "+movie.Title+"，已看 "+Display.Time(item.Position));
            var rowGrid=new Grid();
            rowGrid.ColumnDefinitions.Add(new ColumnDefinition{Width=new GridLength(92)});
            rowGrid.ColumnDefinitions.Add(new ColumnDefinition());
            rowGrid.ColumnDefinitions.Add(new ColumnDefinition{Width=new GridLength(40)});
            var thumb=new Border{Width=80,Height=52,CornerRadius=new CornerRadius(9),Background=Paint("#E9EDE7"),ClipToBounds=true};
            LoadWeekendPoster(movie,thumb,true);rowGrid.Children.Add(thumb);
            var rowText=new StackPanel{VerticalAlignment=VerticalAlignment.Center,Margin=new Thickness(8,0,8,0)};
            rowText.Children.Add(WeekendText(movie.Title,15,WeekendInk,true));
            var remain=WeekendText(item.Duration>item.Position?"剩余 "+Display.Time(item.Duration-item.Position):"已看 "+Display.Time(item.Position),12,"#607568");remain.Margin=new Thickness(0,5,0,0);rowText.Children.Add(remain);
            rowText.HorizontalAlignment=HorizontalAlignment.Stretch;
            var progress=new Grid {Margin=new Thickness(0,0,18,0),Height=5,Background=Paint("#E5EBE4"),VerticalAlignment=VerticalAlignment.Center};
            progress.ColumnDefinitions.Add(new(){Width=new GridLength(item.Percent,GridUnitType.Star)});
            progress.ColumnDefinitions.Add(new(){Width=new GridLength(100-item.Percent,GridUnitType.Star)});
            progress.Children.Add(new Border{Background=Paint(WeekendGreen),CornerRadius=new CornerRadius(3)});
            rowGrid.ColumnDefinitions.Insert(2,new ColumnDefinition{Width=new GridLength(.75,GridUnitType.Star)});
            Grid.SetColumn(progress,2);rowGrid.Children.Add(progress);
            Grid.SetColumn(rowText,1);rowGrid.Children.Add(rowText);
            var go=new Border{Width=34,Height=34,CornerRadius=new CornerRadius(18),Background=Paint("#EDF2EB"),
                Child=new LineIcon("play",13){Foreground=Paint(WeekendGreen)}};
            Grid.SetColumn(go,3);rowGrid.Children.Add(go);row.Content=rowGrid;historyRows.Children.Add(row);
        }
        history.Child=historyGrid;_weekendBottom.Children.Add(history);
        var frames=WeekendCard("#CCE7D0");
        var framesGrid=new Grid {Margin=new Thickness(22,19,22,19)};
        var framesHeader=new StackPanel();
        framesHeader.Children.Add(WeekendText("我的留影  ↗",22,WeekendInk,true));
        var frameCount=WeekendText(P.Frames.Count+" 个瞬间",13,WeekendGreen);frameCount.Margin=new Thickness(0,8,0,0);
        framesHeader.Children.Add(frameCount);framesGrid.Children.Add(framesHeader);
        var frameArea=new Grid{Margin=new Thickness(0,60,0,0)};
        var marks=P.Frames.Take(2).ToArray();
        if(marks.Length==0)
        {
            var empty=WeekendText("播放时按 S 留下喜欢的画面",14,WeekendGreen);
            empty.HorizontalAlignment=HorizontalAlignment.Center;empty.VerticalAlignment=VerticalAlignment.Center;
            empty.TextAlignment=TextAlignment.Center;empty.TextWrapping=TextWrapping.Wrap;frameArea.Children.Add(empty);
        }
        for(int i=0;i<marks.Length;i++)
        {
            var mark=marks[i];
            var polaroid=new Border{Width=148,Height=130,Background=Paint("#FFFEF6"),Padding=new Thickness(6),
                BorderBrush=Paint("#C5D7C3"),BorderThickness=new Thickness(1),CornerRadius=new CornerRadius(4),
                HorizontalAlignment=HorizontalAlignment.Center,VerticalAlignment=VerticalAlignment.Center,
                RenderTransformOrigin=new Point(.5,.5),
                RenderTransform=new TransformGroup{Children=new TransformCollection{new RotateTransform(i==0?-8:9),new TranslateTransform(marks.Length==1?0:i==0?-32:34,0)}}};
            var card=new Grid();
            card.RowDefinitions.Add(new RowDefinition());card.RowDefinitions.Add(new RowDefinition{Height=new GridLength(24)});
            var frameImage=new Border{Background=Paint("#EDF2EA")};
            var caption=WeekendText("",11,WeekendInk);
            frameImage.Child=caption;card.Children.Add(frameImage);
            var title=WeekendText(mark.Title+"  "+Display.Time(mark.Position),10,WeekendInk);Grid.SetRow(title,1);card.Children.Add(title);
            frameImage.Loaded+=async (_,_)=>await LoadFrame(mark,frameImage,caption);
            polaroid.Child=card;frameArea.Children.Add(polaroid);
        }
        framesGrid.Children.Add(frameArea);
        var openFrames=ActionButton("",()=>ShowFrames(),"Flat");openFrames.Background=Brushes.Transparent;
        openFrames.Content=framesGrid;openFrames.HorizontalContentAlignment=HorizontalAlignment.Stretch;openFrames.VerticalContentAlignment=VerticalAlignment.Stretch;
        AutomationProperties.SetName(openFrames,"我的留影，"+P.Frames.Count+" 个瞬间");
        frames.Child=openFrames;Grid.SetColumn(frames,1);_weekendBottom.Children.Add(frames);
        FormaHome.Children.Add(_weekendBottom);
        _homeRows.AddRange([badge,_weekendSave,_weekendTitle,_weekendMeta,actions,pickHeader,draw,savedStack,historyHead,framesHeader]);
        UpdateWeekendHero();
    }

    private void ResizeWeekendHome(double width,double height)
    {
        if(_weekendTop==null || _weekendBottom==null) return;
        _weekendTop.Height=Math.Clamp(width*.265,250,340);
        _weekendBottom.Height=Math.Clamp(width*.28,296,340);
    }

    private void UpdateWeekendHero()
    {
        if(_weekendTitle==null || _weekendMeta==null || _weekendSave==null || _weekendDots==null) return;
        bool any=_focus.Count>0;
        _weekendTitle.Text=any?HeroMovie.Title:"暂无推荐影片";
        _weekendMeta.Text=any?Display.Join(HeroMovie.Year>0?HeroMovie.Year.ToString():"",string.Join(" / ",HeroMovie.Genres.Take(2)),Display.Runtime(HeroMovie.DurationSeconds)):"选择片源后发现更多影片";
        if(_weekendAction!=null && _weekendPlay!=null && _weekendDetails!=null)
        {
            _weekendPlay.IsEnabled=_weekendDetails.IsEnabled=any;
            _weekendAction.Text=any && P.Find(HeroMovie)?.Resume>0?"继续播放":"立即播放";
            AutomationProperties.SetName(_weekendPlay,_weekendAction.Text);
        }
        ((LineIcon)((Border)_weekendSave.Content).Child).Kind=any&&P.IsSaved(HeroMovie)?"marked":"saved";
        AutomationProperties.SetName(_weekendSave,any&&P.IsSaved(HeroMovie)?"移出想看":"加入想看");
        _weekendSave.IsEnabled=any;
        UpdateWeekendSaved();
        bool focusDots=_weekendDots.Children.OfType<Button>().Any(b=>b.IsKeyboardFocused);
        _weekendDots.Children.Clear();
        for(int i=0;i<_focus.Count;i++)
        {
            int index=i;
            var dot=ActionButton("",()=>{_heroIndex=index;UpdateHero();},"Flat");
            dot.Width=18;dot.Height=25;dot.Background=Brushes.Transparent;
            dot.Content=new Border{Width=i==_heroIndex?16:7,Height=7,CornerRadius=new CornerRadius(5),
                Background=Paint(i==_heroIndex?"#FFFFFF":"#8CFFFFFF")};
            AutomationProperties.SetName(dot,"推荐 "+(i+1)+" "+_focus[i].Title);
            _weekendDots.Children.Add(dot);
            if(focusDots && i==_heroIndex) dot.Focus();
        }
    }

    private void UpdateWeekendSaved()
    {
        if(_weekendSavedCount==null || _weekendSavedCollage==null || _weekendOpenSaved==null) return;
        _weekendSavedCount.Text=P.Watchlist.Count+" 部影片";
        AutomationProperties.SetName(_weekendOpenSaved,"我的想看，"+P.Watchlist.Count+" 部影片");
        var savedMovies=Filtered(P.Watchlist).Take(3).ToArray();
        var signature=string.Join("|",savedMovies.Select(m=>m.Identity));
        if(signature==_weekendSavedSignature && _weekendSavedCollage.Children.Count>0)return;
        _weekendSavedSignature=signature;
        _weekendSavedCollage.Children.Clear();
        if(savedMovies.Length==0)
        {
            var empty=WeekendText(P.Watchlist.Count==0?"在影片详情中\n加入想看":"没有符合画质的影片",14,"#6D6381");
            empty.TextWrapping=TextWrapping.Wrap;empty.TextAlignment=TextAlignment.Center;
            empty.HorizontalAlignment=HorizontalAlignment.Center;empty.VerticalAlignment=VerticalAlignment.Center;
            _weekendSavedCollage.Children.Add(empty);
        }
        else for(int i=savedMovies.Length-1;i>=0;i--)
        {
            int offset=i==0?0:i==1?-1:1;
            var poster=new Border{Width=86,Height=125,Background=Paint("#DED4EE"),
                BorderBrush=Paint("#FFFFFF"),BorderThickness=new Thickness(4),CornerRadius=new CornerRadius(6),
                HorizontalAlignment=HorizontalAlignment.Center,VerticalAlignment=VerticalAlignment.Center,
                RenderTransformOrigin=new Point(.5,.5),
                RenderTransform=new TransformGroup{Children=new TransformCollection{new RotateTransform(offset*11),new TranslateTransform(offset*27,Math.Abs(offset)*7)}}};
            LoadWeekendPoster(savedMovies[i],poster);
            _weekendSavedCollage.Children.Add(poster);
        }
    }
    private void LoadWeekendPoster(Film movie,Border target,bool wide=false)
    {
        var url=wide && movie.Backdrop.Length>0?movie.Backdrop:movie.Poster;
        if(url.Length==0) return;
        target.Loaded+=LoadOnce;
        async void LoadOnce(object sender,RoutedEventArgs args)
        {
            target.Loaded-=LoadOnce;
            var image=await _desk.Pictures.Get(url,wide?400:220);
            if(image!=null && target.IsLoaded)
                target.Background=new ImageBrush(image){Stretch=Stretch.UniformToFill};
        }
    }
}
