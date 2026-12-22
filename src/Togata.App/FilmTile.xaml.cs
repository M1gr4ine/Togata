using System.Windows.Automation;
using System.Windows.Media.Animation;

namespace Togata.App;

public partial class FilmTile : UserControl
{
    public Film Movie { get; private set; }
    private readonly MainWindow _owner;
    private readonly bool _wide;
    private readonly MovieDesk _desk;
    private string _image = "";
    internal ImageSource? Preview => (Picture.Background as ImageBrush)?.ImageSource;

    internal QualityMode? ShelfGrade { get; set; }
    private MovieSource? _oneTime;

    internal FilmTile(MainWindow owner, MovieDesk desk, Film film, bool wide, QualityMode? grade=null)
    {
        InitializeComponent();
        _owner = owner;
        _desk = desk;
        Movie = film;
        _wide = wide;
        ShelfGrade = grade;
        Hit.GotKeyboardFocus += (_,_) => FocusRing.Visibility=Visibility.Visible;
        Hit.LostKeyboardFocus += (_,_) => FocusRing.Visibility=Visibility.Collapsed;
        if(owner.Look=="material")
        {
            TextMat.Padding=new Thickness(7,9,5,0);
            NameLabel.FontWeight=FontWeights.Medium;
        }
        Info.GotKeyboardFocus+=(_,_)=>Fade(Info,1,120);
        Info.LostKeyboardFocus+=(_,_)=>{if(!IsMouseOver) Fade(Info,0,150);};
        Hit.PreviewMouseLeftButtonDown+=(_,_)=>Press(true);
        Hit.PreviewMouseLeftButtonUp+=(_,_)=>Press(false);
        Refresh(film);
    }

    internal static double ArtHeight(double width,bool wide) =>
        Math.Round((Math.Max(114,width)-16)*(wide ? .5625 : 1.408));

    public void SizeTile(double width)
    {
        if(Width==Math.Max(114,width))return;
        Width = Math.Max(114,width);
        Resolution.Compact=Width<155;
        ImageArea.Height = ArtHeight(Width,_wide);
    }

    public void Refresh(Film movie)
    {
        if(Movie.Id!=movie.Id)
        {
            // A recycled slot must never display the previous movie while a
            // request is still in flight. Load the new art only in the viewport.
            _image="";
            Picture.Background=null;
            Fallback.Visibility=Visibility.Visible;
        }
        Movie = movie;
        NameLabel.Text = Movie.Title;
        Fallback.Text = Movie.Title;
        SavedMark.Visibility=!IsMouseOver && _desk.Profile.IsSaved(Movie) ? Visibility.Visible : Visibility.Collapsed;
        var sources = _desk.LibrarySources(Movie,ShelfGrade);
        _oneTime=ShelfGrade is { } grade ? QualityPolicy.ShelfRoute(Movie,grade,sources) : null;
        var best = _oneTime ?? sources.Where(s=>s.KnownSize).MaxBy(s=>s.Rank);
        RefreshGrades();
        var progress = _desk.Profile.Find(Movie);
        Meter.Visibility = TimeFlag.Visibility = progress == null ? Visibility.Collapsed : Visibility.Visible;
        if (progress != null)
        {
            Fill.Width = new GridLength(progress.Percent,GridUnitType.Star);
            Rest.Width = new GridLength(100-progress.Percent,GridUnitType.Star);
            FlagLabel.Text = progress.Finished ? "已看完" : Display.Time(progress.Position);
        }
        string year = Movie.Year > 0 ? Movie.Year.ToString() : "";
        Metadata.Text = Movie.Indexed ? Display.Join(year, Movie.Genres.FirstOrDefault(),Display.Runtime(Movie.DurationSeconds)) :
            Display.Join(year, Display.Runtime(Movie.DurationSeconds),
            Movie.SilentCopy ? "无声轨" : Movie.Origin == Origin.Community || sources.Count > 1 && _owner.Searching
                ? $"{sources.Count} 条线路" : Movie.Genres.FirstOrDefault() ?? (best?.Local == true ? "本地" : "网络影片"));
        if(sources.Any(s=>s.BtEdition!=null))Metadata.Text=Display.Join(Metadata.Text,"BT");
        AutomationProperties.SetName(Info, Movie.Title + " 详情与线路");
        if (_image.Length>0) LoadPicture();
    }

    internal void RefreshGrades()
    {
        _owner.SetBadges(Resolution,Movie,ShelfGrade);
        var available=Resolution.Text.Length==0?"":"可用画质 "+Resolution.Text;
        var year=Movie.Year>0?Movie.Year.ToString():"";
        AutomationProperties.SetName(Hit,Display.Join((_oneTime==null?"播放 ":_oneTime.Quality+" 播放 ") + Movie.Title,year,available));
        Hit.ToolTip=Display.Join(Movie.Title, Movie.Meta, available, _oneTime==null?"":"本次播放 "+_oneTime.Quality);
    }

    internal void LoadInView(ScrollViewer viewer)
    {
        if(!IsVisible || !IsLoaded || !viewer.IsAncestorOf(this)) return;
        var pos=TransformToAncestor(viewer).Transform(new Point(0,0));
        LoadAt(pos.Y,viewer.ActualHeight);
    }

    internal void LoadAt(double y,double viewport)
    {
        if(y<=viewport+250 && y+HeightOfTile>=-165)LoadPicture();
        else UnloadDistantArt(y,viewport);
    }

    private double HeightOfTile=>ActualHeight>0?ActualHeight:ImageArea.Height+74;

    internal void UnloadDistantArt(double y,double viewport)
    {
        if (_image.Length==0 || y<=viewport*3 && y+HeightOfTile>=-viewport*2)return;
        _image="";
        Picture.Background=null;
        Fallback.Visibility=Visibility.Visible;
    }

    private async void LoadPicture()
    {
        string url = _wide && Movie.Backdrop.Length > 0 ? Movie.Backdrop : Movie.Poster;
        if (url.Length==0 || url==_image) return;
        _image = url;
        var bitmap = await _desk.Pictures.Get(url, _wide ? 660 : 394);
        if (_image != url) return;
        if (bitmap==null) { _image=""; Picture.Background=null; Fallback.Visibility=Visibility.Visible; return; }
        var brush=new ImageBrush(bitmap){Stretch=Stretch.UniformToFill};
        if(brush.CanFreeze)brush.Freeze();
        Picture.Background=brush;
        Fallback.Visibility = Visibility.Hidden;
    }

    // Animate only the active tile. Render-only opacity and scale avoid relayout.
    // Restart from the current value when the pointer reverses direction.
    private void Animate(DependencyObject element,DependencyProperty property,double value,int milliseconds)
    {
        double from=(double)element.GetValue(property);
        var animated=(IAnimatable)element;
        animated.BeginAnimation(property,null);
        element.SetValue(property,value);
        if(!BrowseMotion.Enabled(this) || Math.Abs(from-value)<0.001) return;
        animated.BeginAnimation(property,new DoubleAnimation(from,value,TimeSpan.FromMilliseconds(milliseconds))
        {
            EasingFunction=new CubicEase{EasingMode=EasingMode.EaseOut},
            FillBehavior=FillBehavior.Stop
        },HandoffBehavior.SnapshotAndReplace);
    }

    private void Fade(UIElement element,double value,int milliseconds)=>
        Animate(element,OpacityProperty,value,milliseconds);

    private void Press(bool pressed)
    {
        if(PlayMark.Visibility!=Visibility.Visible) return;
        var scale=pressed ? .91 : 1;
        Animate(PlayScale,ScaleTransform.ScaleXProperty,scale,pressed?85:160);
        Animate(PlayScale,ScaleTransform.ScaleYProperty,scale,pressed?85:160);
    }

    private void Entered(object sender, MouseEventArgs e)
    {
        Tint.Visibility=Visibility.Visible;
        PlayMark.Visibility=Resolution.ActualHeight+12<(ImageArea.ActualHeight-PlayMark.Height)/2
            ?Visibility.Visible:Visibility.Collapsed;
        Fade(Tint,1,160);
        if(PlayMark.Visibility==Visibility.Visible)
        {
            Fade(PlayMark,1,180);
            Animate(PlayScale,ScaleTransform.ScaleXProperty,1,180);
            Animate(PlayScale,ScaleTransform.ScaleYProperty,1,180);
        }
        SavedMark.Visibility=Visibility.Collapsed;
        Fade(Info,1,140);
        _owner.FocusFilm(Movie,_oneTime);
    }

    private void LeftTile(object sender, MouseEventArgs e)
    {
        Fade(Tint,0,150);
        Fade(PlayMark,0,150);
        Animate(PlayScale,ScaleTransform.ScaleXProperty,.94,150);
        Animate(PlayScale,ScaleTransform.ScaleYProperty,.94,150);
        if(!Info.IsKeyboardFocused) Fade(Info,0,150);
        SavedMark.Visibility=_desk.Profile.IsSaved(Movie)?Visibility.Visible:Visibility.Collapsed;
        if (!Hit.IsKeyboardFocused) FocusRing.Visibility = Visibility.Collapsed;
    }

    internal void FocusCard() { Hit.BringIntoView();Hit.Focus(); }

    private void PlayClick(object sender, RoutedEventArgs e)
    {
        if(ShelfGrade!=null && Movie.Indexed) { _owner.Play(Movie,once:ShelfGrade); return; }
        if(ShelfGrade!=null && _oneTime==null) { _owner.Details(Movie); return; }
        _owner.Play(Movie,_oneTime,once:ShelfGrade);
    }
    private void InfoClick(object sender, RoutedEventArgs e) => _owner.Details(Movie,shelfGrade:ShelfGrade);
    private void RightClick(object sender, MouseButtonEventArgs e) { e.Handled = true; _owner.Details(Movie,shelfGrade:ShelfGrade); }
}
