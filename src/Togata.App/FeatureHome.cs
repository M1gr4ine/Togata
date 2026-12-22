using System.Windows.Automation;
using System.Windows.Data;

namespace Togata.App;

public partial class MainWindow
{
    private Grid? _featureRoot;
    private ColumnDefinition? _featureColumn;
    private TextBlock? _featureTitle, _featureOriginal, _featureMeta, _featureDescription, _featureCounter;
    private Button? _featurePlay, _featureSave;
    private StackPanel? _featureDots;
    private QualityBadges? _featureBadges;
    private bool FeaturePoster => Look=="poster";

    // The artwork is bound to the existing asynchronously loaded cover. This keeps
    // the actual catalog, quality filtering and stale-request guard in one place.
    private void BuildFeatureHome()
    {
        FormaHome.Children.Clear();
        _featureRoot = new Grid { ClipToBounds=true };
        _featureColumn = null;
        if (FeaturePoster) BuildPosterFeature(_featureRoot);
        else BuildDuskFeature(_featureRoot);
        FormaHome.Children.Add(_featureRoot);
        UpdateFeatureHero();
    }

    private Image FeatureImage(Image source)
    {
        var image = new Image { Stretch=Stretch.UniformToFill };
        RenderOptions.SetBitmapScalingMode(image,BitmapScalingMode.HighQuality);
        image.SetBinding(Image.SourceProperty,new Binding(nameof(Image.Source)) { Source=source });
        image.SetBinding(OpacityProperty,new Binding(nameof(Opacity)) { Source=source });
        return image;
    }

    private static TextBlock FeatureText(double size,string color,FontWeight weight,string text="")
        => new() { Text=text,FontSize=size, Foreground=Paint(color), FontWeight=weight,
                   FontFamily=new FontFamily("Segoe UI, Microsoft YaHei UI"), TextTrimming=TextTrimming.CharacterEllipsis };

    private Button FeatureAction(string title,string icon,Action action,string background,string foreground,
        string? border=null,double radius=0,bool compact=false)
    {
        var button=ActionButton("",action,"Flat");
        button.ToolTip=title;
        button.HorizontalContentAlignment=HorizontalAlignment.Stretch;
        button.VerticalContentAlignment=VerticalAlignment.Stretch;
        AutomationProperties.SetName(button,title);
        var row=new StackPanel { Orientation=Orientation.Horizontal, HorizontalAlignment=HorizontalAlignment.Center };
        row.Children.Add(new LineIcon(icon,18) { Foreground=Paint(foreground), Margin=new Thickness(0,0,compact?0:9,0) });
        if (!compact) row.Children.Add(FeatureText(15,foreground,FontWeights.SemiBold,title));
        var frame=new Border { Background=Paint(background), BorderBrush=Paint(border??background),
            BorderThickness=new Thickness(1), CornerRadius=new CornerRadius(radius), Padding=new Thickness(compact?14:20,0,compact?14:20,0),
            Child=row };
        button.Content=frame;
        button.IsKeyboardFocusedChanged+=(_,_)=> {
            frame.BorderBrush=Paint(button.IsKeyboardFocused?"#FFB49E":border??background);
            frame.BorderThickness=new Thickness(button.IsKeyboardFocused?2:1);
        };
        button.Height=50;
        return button;
    }

    private void BuildDuskFeature(Grid root)
    {
        root.Background=Paint("#0A1014");
        root.Children.Add(FeatureImage(PreviousHero));
        root.Children.Add(FeatureImage(HeroImage));
        root.Children.Add(new Border { IsHitTestVisible=false, Background=ShadeGradient(false,
            (0,"#F5091014"),(.30,"#C7091014"),(.58,"#4B091014"),(1,"#06091014")) });
        root.Children.Add(new Border { IsHitTestVisible=false, Background=ShadeGradient(true,
            (0,"#5D091014"),(.44,"#00091014"),(.78,"#42091014"),(1,"#F2091014")) });

        var content=new StackPanel { HorizontalAlignment=HorizontalAlignment.Left, VerticalAlignment=VerticalAlignment.Center,
            Margin=new Thickness(48,72,0,15), MaxWidth=520 };
        var labelRow=new StackPanel { Orientation=Orientation.Horizontal, Margin=new Thickness(0,0,0,12) };
        labelRow.Children.Add(new Border { Width=38,Height=3,Background=Paint("#FF785A"),Margin=new Thickness(0,0,14,0) });
        labelRow.Children.Add(FeatureText(14,"#F8D4C5",FontWeights.Bold,"本周精选"));
        _featureCounter=FeatureText(13,"#EAE6E2",FontWeights.Medium);
        _featureCounter.Margin=new Thickness(24,0,0,0); labelRow.Children.Add(_featureCounter);
        content.Children.Add(labelRow);
        _featureTitle=FeatureText(67,"#FFFCF6",FontWeights.Bold);
        _featureTitle.TextWrapping=TextWrapping.NoWrap;
        content.Children.Add(_featureTitle);
        _featureOriginal=FeatureText(20,"#EEE7DD",FontWeights.Medium);
        _featureOriginal.Margin=new Thickness(1,4,0,0);
        content.Children.Add(_featureOriginal);
        _featureMeta=FeatureText(14,"#F1EFED",FontWeights.Medium);
        _featureMeta.Margin=new Thickness(2,17,0,0);content.Children.Add(_featureMeta);
        _featureBadges=new QualityBadges { Margin=new Thickness(1,9,0,0) };content.Children.Add(_featureBadges);
        _featureDescription=FeatureText(15,"#E7E7E5",FontWeights.Normal);
        _featureDescription.TextWrapping=TextWrapping.Wrap;_featureDescription.MaxHeight=50;
        _featureDescription.LineHeight=24;_featureDescription.Margin=new Thickness(2,16,0,0);
        content.Children.Add(_featureDescription);
        var actions=new StackPanel { Orientation=Orientation.Horizontal,Margin=new Thickness(0,22,0,0) };
        _featurePlay=FeatureAction("立即播放","play",()=>Play(HeroMovie),"#FFFCF7","#151A18",radius:26);
        _featureSave=FeatureAction("加入想看","saved",()=>ToggleSaved(HeroMovie),"#252C31","#FFFFFF","#8AFFFFFF",25,true);
        _featureSave.Margin=new Thickness(12,0,0,0);
        var info=FeatureAction("影片详情","info",()=>Details(HeroMovie),"#252C31","#FFFFFF","#8AFFFFFF",25,true);
        info.Margin=new Thickness(10,0,0,0);
        actions.Children.Add(_featurePlay);actions.Children.Add(_featureSave);actions.Children.Add(info);
        content.Children.Add(actions);
        root.Children.Add(content);
        SetCoverCopy(content);

        var nav=new StackPanel { Orientation=Orientation.Horizontal,HorizontalAlignment=HorizontalAlignment.Right,
            VerticalAlignment=VerticalAlignment.Bottom,Margin=new Thickness(0,0,40,32) };
        _featureDots=new StackPanel { Orientation=Orientation.Horizontal,VerticalAlignment=VerticalAlignment.Center,Margin=new Thickness(0,0,10,0) };
        nav.Children.Add(_featureDots);
        var prev=FeatureAction("上一部","left",()=>MoveFeature(-1),"#44091014","#FFFFFF","#80FFFFFF",22,true);
        var next=FeatureAction("下一部","right",()=>MoveFeature(1),"#44091014","#FFFFFF","#80FFFFFF",22,true);
        prev.Height=44;next.Height=44;next.Margin=new Thickness(8,0,0,0);
        nav.Children.Add(prev);nav.Children.Add(next);root.Children.Add(nav);
        _homeRows.Add(nav);
    }

    private void BuildPosterFeature(Grid root)
    {
        root.Margin=new Thickness(0,18,0,18);
        _featureColumn=new ColumnDefinition { Width=new GridLength(.39,GridUnitType.Star), MinWidth=260 };
        root.ColumnDefinitions.Add(_featureColumn);
        root.ColumnDefinitions.Add(new ColumnDefinition { Width=new GridLength(.61,GridUnitType.Star), MinWidth=300 });
        var art=new Grid { ClipToBounds=true };
        art.Children.Add(FeatureImage(PreviousHero));
        art.Children.Add(FeatureImage(HeroImage));
        art.Children.Add(new Border { IsHitTestVisible=false,Background=ShadeGradient(true,
            (0,"#03000000"),(.72,"#08000000"),(1,"#56000000")) });
        Grid.SetColumn(art,1);root.Children.Add(art);
        var panel=new Grid { Background=Paint("#FF4D27"),ClipToBounds=true };
        panel.RowDefinitions.Add(new RowDefinition { Height=GridLength.Auto });
        panel.RowDefinitions.Add(new RowDefinition { Height=new GridLength(1,GridUnitType.Star) });
        panel.RowDefinitions.Add(new RowDefinition { Height=GridLength.Auto });
        panel.Margin=new Thickness(0);root.Children.Add(panel);

        var top=new Grid { Margin=new Thickness(28,23,28,0) };
        top.ColumnDefinitions.Add(new ColumnDefinition());top.ColumnDefinitions.Add(new ColumnDefinition { Width=GridLength.Auto });
        top.Children.Add(FeatureText(14,"#151715",FontWeights.Bold,"本期放映"));
        _featureCounter=FeatureText(14,"#151715",FontWeights.Bold);
        Grid.SetColumn(_featureCounter,1);top.Children.Add(_featureCounter);panel.Children.Add(top);
        var center=new StackPanel { VerticalAlignment=VerticalAlignment.Center,Margin=new Thickness(28,8,28,8) };
        center.Children.Add(new Border { Height=1,Background=Paint("#66151715"),Margin=new Thickness(0,0,0,14) });
        _featureOriginal=FeatureText(48,"#141715",FontWeights.Black);
        _featureOriginal.TextWrapping=TextWrapping.NoWrap;
        _featureOriginal.FontFamily=new FontFamily("Segoe UI Black, Microsoft YaHei UI");
        center.Children.Add(_featureOriginal);
        _featureTitle=FeatureText(30,"#141715",FontWeights.Bold);
        _featureTitle.TextWrapping=TextWrapping.NoWrap;_featureTitle.Margin=new Thickness(0,10,0,0);
        center.Children.Add(_featureTitle);
        _featureMeta=FeatureText(13,"#151715",FontWeights.SemiBold);_featureMeta.Margin=new Thickness(1,12,0,0);
        center.Children.Add(_featureMeta);
        _featureBadges=new QualityBadges { Margin=new Thickness(0,8,0,0) };center.Children.Add(_featureBadges);
        _featureDescription=null;Grid.SetRow(center,1);panel.Children.Add(center);

        var actions=new StackPanel { Orientation=Orientation.Horizontal,Margin=new Thickness(28,0,20,28) };
        _featurePlay=FeatureAction("立即播放","play",()=>Play(HeroMovie),"#141715","#FFFFFF");
        _featureSave=FeatureAction("加入想看","saved",()=>ToggleSaved(HeroMovie),"#FF4D27","#141715","#141715",0,true);
        _featureSave.Margin=new Thickness(9,0,0,0);
        var info=FeatureAction("影片详情","info",()=>Details(HeroMovie),"#FF4D27","#141715","#141715",0,true);
        info.Margin=new Thickness(9,0,0,0);
        actions.Children.Add(_featurePlay);actions.Children.Add(_featureSave);actions.Children.Add(info);
        Grid.SetRow(actions,2);panel.Children.Add(actions);
        var nav=new StackPanel { Orientation=Orientation.Horizontal,HorizontalAlignment=HorizontalAlignment.Right,VerticalAlignment=VerticalAlignment.Bottom };
        var prev=FeatureAction("上一部","left",()=>MoveFeature(-1),"#141715","#FFFFFF",compact:true);
        var next=FeatureAction("下一部","right",()=>MoveFeature(1),"#141715","#FFFFFF",compact:true);
        nav.Children.Add(prev);nav.Children.Add(next);Grid.SetColumn(nav,1);root.Children.Add(nav);
        _homeRows.AddRange([top,_featureOriginal,_featureTitle,_featureMeta,_featureBadges,actions,nav]);
        _featureDots=null;
    }

    private void MoveFeature(int direction)
    {
        if (_focus.Count==0) return;
        _heroIndex=(_heroIndex+_focus.Count+direction)%_focus.Count;
        UpdateHero();
    }

    private void ResizeFeatureHome(double width,double height)
    {
        if (_featureRoot==null) return;
        _featureRoot.Height=FeaturePoster?Math.Clamp(height*.54,300,440):Math.Clamp(height*.72,390,650);
        if (_featureColumn!=null) _featureColumn.Width=new GridLength(width<980?.43:.39,GridUnitType.Star);
        SizeFeatureText();
    }

    private (TextBlock? Label,string Title,string Original,double Room,bool Small,double Scale) _featureMetrics;

    private void SizeFeatureText()
    {
        if(_featureRoot==null || _featureTitle==null || _featureOriginal==null)return;
        double w=Math.Max(280,Body.ActualWidth-(FeaturePoster?2*Gutter:0));
        bool small=_featureRoot.Height<(FeaturePoster?360:490);
        var room=FeaturePoster?w*(w<980?.41:.39)-58:Math.Min(515,w*.56);
        var metrics=(_featureTitle,_featureTitle.Text,_featureOriginal.Text,room,small,VisualTreeHelper.GetDpi(this).PixelsPerDip);
        if(_featureMetrics==metrics)return;
        _featureMetrics=metrics;
        void Fit(TextBlock label,double preferred,double min)
        {
            label.MaxWidth=room;
            var run=new FormattedText(label.Text,System.Globalization.CultureInfo.CurrentUICulture,
                FlowDirection.LeftToRight,new Typeface(label.FontFamily,FontStyles.Normal,label.FontWeight,FontStretches.Normal),
                preferred,label.Foreground,VisualTreeHelper.GetDpi(this).PixelsPerDip);
            label.FontSize=Math.Clamp(Math.Floor(preferred*room/Math.Max(1,run.WidthIncludingTrailingWhitespace)),min,preferred);
            label.ToolTip=label.Text;
        }
        Fit(_featureTitle,FeaturePoster?small?25:35:small?54:79,FeaturePoster?20:32);
        Fit(_featureOriginal,FeaturePoster?small?42:78:21,FeaturePoster?22:15);
        if(_featureDescription!=null)_featureDescription.Visibility=Visible(!small);
    }

    private void UpdateFeatureHero()
    {
        if (_featureRoot==null || Look is not ("dusk" or "poster")) return;
        bool available=_focus.Count>0;
        _featureRoot.Visibility=Visible(available);
        if (!available) return;
        var film=HeroMovie;
        _featureTitle!.Text=film.Title;
        string original=film.OriginalTitle;
        if (string.IsNullOrWhiteSpace(original)||original==film.Title) original=film.Director??"";
        _featureOriginal!.Text=FeaturePoster?original.ToUpperInvariant():original;
        _featureOriginal.Visibility=Visible(original.Length>0);
        SizeFeatureText();
        var progress=P.Find(film);
        _featureMeta!.Text=Display.Join(film.Year>0?film.Year.ToString():"",Display.Runtime(film.DurationSeconds),string.Join(" / ",film.Genres.Take(2)),progress?.Resume>0?"已看到 "+Display.Time(progress.Resume):"");
        if (_featureBadges!=null) SetBadges(_featureBadges,film,large:true);
        if (_featureDescription!=null) _featureDescription.Text=film.Description;
        _featureCounter!.Text=$"{_heroIndex+1:00}   /   {_focus.Count:00}";
        string play=P.Find(film)?.Resume>0?"继续播放":"立即播放";
        SetFeatureButton(_featurePlay!,play);
        bool saved=P.IsSaved(film);
        SetFeatureButton(_featureSave!,saved?"移出想看":"加入想看");
        if (_featureSave!.Content is Border { Child:StackPanel saveRow } && saveRow.Children[0] is LineIcon icon)
            icon.Kind=saved?"marked":"saved";
        if (_featureDots==null) return;
        bool restoreDotFocus=_featureDots.Children.OfType<Button>().Any(b=>b.IsKeyboardFocused);
        _featureDots.Children.Clear();
        for(int i=0;i<_focus.Count;i++)
        {
            int index=i;
            var dot=ActionButton("",()=>{_heroIndex=index;UpdateHero();},"Flat");
            dot.Width=30;dot.Height=36;dot.ToolTip=_focus[i].Title;
            AutomationProperties.SetName(dot,"选择 "+_focus[i].Title);
            var focusFrame=new Border { BorderThickness=new Thickness(1),BorderBrush=Brushes.Transparent,CornerRadius=new CornerRadius(4),
                Child=new Border { Width=22,Height=3,Background=Paint(i==_heroIndex?"#FFFFFF":"#80FFFFFF"),CornerRadius=new CornerRadius(2) } };
            dot.Content=focusFrame;
            dot.IsKeyboardFocusedChanged+=(_,_)=>focusFrame.BorderBrush=dot.IsKeyboardFocused?Paint("#FFB49E"):Brushes.Transparent;
            _featureDots.Children.Add(dot);
            if (restoreDotFocus && i==_heroIndex) dot.Focus();
        }
    }

    private static void SetFeatureButton(Button button,string title)
    {
        button.ToolTip=title;AutomationProperties.SetName(button,title);
        if (button.Content is Border { Child:StackPanel row } && row.Children.Count>1 && row.Children[1] is TextBlock label)
            label.Text=title;
    }
}
