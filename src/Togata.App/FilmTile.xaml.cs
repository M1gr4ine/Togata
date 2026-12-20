using System.Windows.Automation;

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
        Info.GotKeyboardFocus+=(_,_)=>Info.Opacity=1;
        Info.LostKeyboardFocus+=(_,_)=>{if(!IsMouseOver) Info.Opacity=0;};
        Refresh(film);
    }

    public void SizeTile(double width)
    {
        Width = Math.Max(114,width);
        Resolution.Compact=Width<155;
        ImageArea.Height = Math.Round((Width-16) * (_wide ? 0.5625 : 1.408));
    }

    public void Refresh(Film movie)
    {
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
        if(pos.Y<=viewer.ActualHeight+220 && pos.Y+ActualHeight>=-125) LoadPicture();
        else if (_image.Length>0 && (pos.Y>viewer.ActualHeight*3 || pos.Y+ActualHeight < -viewer.ActualHeight*2))
        {
            _image="";
            Picture.Background=null;
            Fallback.Visibility=Visibility.Visible;
        }
    }

    private async void LoadPicture()
    {
        string url = _wide && Movie.Backdrop.Length > 0 ? Movie.Backdrop : Movie.Poster;
        if (url.Length==0 || url==_image) return;
        _image = url;
        var bitmap = await _desk.Pictures.Get(url, _wide ? 660 : 394);
        if (_image != url) return;
        if (bitmap==null) { _image=""; Picture.Background=null; Fallback.Visibility=Visibility.Visible; return; }
        Picture.Background = new ImageBrush(bitmap) { Stretch = Stretch.UniformToFill };
        Fallback.Visibility = Visibility.Hidden;
    }

    private void Entered(object sender, MouseEventArgs e)
    {
        Tint.Visibility=Visibility.Visible;
        PlayMark.Visibility=Resolution.ActualHeight+12<(ImageArea.ActualHeight-PlayMark.Height)/2
            ?Visibility.Visible:Visibility.Collapsed;
        SavedMark.Visibility=Visibility.Collapsed;
        Info.Opacity=1;
        _owner.FocusFilm(Movie,_oneTime);
    }

    private void LeftTile(object sender, MouseEventArgs e)
    {
        Tint.Visibility=PlayMark.Visibility=Visibility.Collapsed;
        if(!Info.IsKeyboardFocused) Info.Opacity=0;
        SavedMark.Visibility=_desk.Profile.IsSaved(Movie)?Visibility.Visible:Visibility.Collapsed;
        if (!Hit.IsKeyboardFocused) FocusRing.Visibility = Visibility.Collapsed;
    }

    private void PlayClick(object sender, RoutedEventArgs e)
    {
        if(ShelfGrade!=null && Movie.Indexed) { _owner.Play(Movie,once:ShelfGrade); return; }
        if(ShelfGrade!=null && _oneTime==null) { _owner.Details(Movie); return; }
        _owner.Play(Movie,_oneTime,once:ShelfGrade);
    }
    private void InfoClick(object sender, RoutedEventArgs e) => _owner.Details(Movie,shelfGrade:ShelfGrade);
    private void RightClick(object sender, MouseButtonEventArgs e) { e.Handled = true; _owner.Details(Movie,shelfGrade:ShelfGrade); }
}
