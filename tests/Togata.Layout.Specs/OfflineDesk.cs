global using System.IO;
global using System.Windows;
global using System.Windows.Controls;
global using System.Windows.Input;
global using System.Windows.Media;
global using System.Windows.Media.Imaging;
global using System.Windows.Automation;
global using Togata.Core;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Windows.Controls.Primitives;

namespace Togata.App;

// The application assembly, its entry point and its service constructors are
// intentionally absent. Only the in-memory model and the compiled view are used.
internal static class App
{
    internal static bool BackgroundCheck=>true;
    internal static void Log(string text)=>throw new InvalidOperationException(text);
    internal static string ContentPath => Path.Combine(AppContext.BaseDirectory, "content");
}

internal sealed class MovieDesk
{
    public Profile Profile { get; } = new() { Online = false, Warmup = false, Remember = false, UseArchive = false };
    public Artwork Pictures { get; } = new();
    internal long BrowseRevision {get;set;}
    internal IReadOnlyList<BtMeasurement> BtMeasurements=>[];
    public GradeIndex Grades {get;}=new();
    public StationGrades Samples {get;}=new();
    public IEnumerable<MovieSource> Eligible(Film film)=>film.Sources;
    public IEnumerable<MovieSource> LibraryEligible(Film film)=>Eligible(film);
    public List<MovieSource> LibrarySources(Film film,QualityMode? grade=null)=>Sources(film,grade);
    public List<Film> Films { get; }
    public IEnumerable<Film> PublicFilms=>Films.Where(Catalog.Browseable);
    public IReadOnlyList<Film> DirectoryFilms=>[];
    public IEnumerable<Film> ForeignFilms=>PublicFilms.Where(f=>Catalog.Station(f)!=null);
    public IReadOnlyList<Film> Features => [];
    public List<SourceRule> DefaultRules { get; } = [];
    private readonly Dictionary<string,int> _counts=[];
    public IEnumerable<SourceRule> ForeignRules=>new[]{Catalog.Recent,Catalog.Documentaries,Catalog.World,Catalog.Nasa}.Where(site=>Count(site)>0);
    public IEnumerable<SourceRule> AllRules => DefaultRules.Concat(ForeignRules);
    public (bool LoadedExisting, bool Mock) Store => (false,true);
    public Dictionary<string,string> Status { get; } = [];
    public MovieDesk Finder => this;
    public MovieDesk Sites => this;
    public int Count(SourceRule rule) => _counts.GetValueOrDefault(rule.Id);

    public MovieDesk()
    {
        using var stations=JsonDocument.Parse(File.ReadAllBytes(Path.Combine(App.ContentPath,"stations.json")));
        var foreign=stations.RootElement.GetProperty("foreign");
        _counts.Add(Catalog.Recent.Id,foreign.GetProperty("recent").GetInt32());
        _counts.Add(Catalog.Nasa.Id,foreign.GetProperty("nasa").GetInt32());
        _counts.Add(Catalog.Documentaries.Id,foreign.GetProperty("documentaries").GetInt32());
        _counts.Add(Catalog.World.Id,foreign.GetProperty("world").GetInt32());
        foreach (var row in stations.RootElement.GetProperty("rows").EnumerateArray())
        {
            var name=row.GetProperty("label").GetString()!;
            var host=row.GetProperty("host").GetString()!;
            if (Uri.CheckHostName(host)!=UriHostNameType.Dns) throw new InvalidDataException("Station hostname");
            var rule=new SourceRule(name,"https://"+host+"/") {
                DirectoryOnly=row.GetProperty("directory").GetBoolean(),
                Recommended=row.GetProperty("recommended").GetBoolean(),
                FeatureOnly=row.GetProperty("featureOnly").GetBoolean()
            };
            DefaultRules.Add(rule);
            _counts.Add(rule.Id,row.GetProperty("count").GetInt32());
        }
        var file = Path.Combine(App.ContentPath, "films.json");
        Films = JsonSerializer.Deserialize<List<Film>>(File.ReadAllBytes(file), JsonSerializerOptions.Web) ?? [];
        if (Films.Count != 16 || Films.Any(f => f.Indexed || f.DurationSeconds<900 ||
            !f.Credit.Contains("Internet Archive") || f.Sources.Length == 0 || f.Sources.Any(s => s.Url.Length != 0) ||
            f.Website.Length != 0 || f.Subtitles.Length != 0 || !Artwork.Known(f.Poster) || f.Backdrop.Length != 0))
            throw new InvalidDataException("Unexpected fixture");
        // Non-address identifiers keep availability separate from missing URLs.
        Films=Films.Select(f=>WithKeys(f with {Origin=Origin.Classics})).ToList();
        Grades.Reset(Films);
    }

    public static Film WithKeys(Film film) => film with { Sources=film.Sources.Select((s,i)=>s with { Url="fixture-"+i }).ToArray() };
    public List<MovieSource> Sources(Film film,QualityMode? grade=null) => MovieSource.RankFor(film.Sources, grade??Profile.Quality).ToList();
}

internal sealed class Artwork
{
    internal static bool Known(string relative)=>Regex.IsMatch(relative, @"\Aimages/classics/[a-z0-9-]+\.jpg\z") || Regex.IsMatch(relative, @"\Aimages/(charge|wing-it|spring)(-poster)?\.jpg\z");
    public Task<BitmapSource?> Get(string relative, int width) => Task.FromResult<BitmapSource?>(Read(relative, width));
    internal bool CacheArt;
    private readonly Dictionary<(string,int),BitmapSource> _images=[];
    internal BitmapSource Read(string relative, int width)
    {
        if(CacheArt && _images.TryGetValue((relative,width),out var cached))return cached;
        if (!Known(relative)) throw new InvalidDataException("Unknown still");
        var image = new BitmapImage();
        using var stream = File.OpenRead(Path.Combine(App.ContentPath, relative));
        image.BeginInit();
        image.CreateOptions = BitmapCreateOptions.IgnoreColorProfile;
        image.CacheOption = BitmapCacheOption.OnLoad;
        image.DecodePixelWidth = width;
        image.StreamSource = stream;
        image.EndInit();
        image.Freeze();
        if(CacheArt)_images[(relative,width)]=image;
        return image;
    }
}

public partial class FilmTile
{
    // Detached visuals have no Loaded notification. Get() completes synchronously.
    internal void BindOfflinePicture() => LoadPicture();
    internal Border Still => Picture;
    internal string Badge => Resolution.Text;
    internal int Marked => Resolution.Highlight;
    internal object BadgeBounds()
    {
        string Box(FrameworkElement e)=>e.TransformToAncestor(this).TransformBounds(new Rect(e.RenderSize)).ToString();
        return new { cover=Box(Picture),info=Box(Info),saved=Box(SavedMark),
            chips=Resolution.Children.OfType<Border>().Select(b=>new {label=((TextBlock)b.Child).Text,box=Box(b)}).ToArray()};
    }
    internal bool LabelsFit()
    {
        Rect Box(FrameworkElement e)=>e.TransformToAncestor(this).TransformBounds(new Rect(e.RenderSize));
        var cover=Box(Picture);
        var chips=Resolution.Children.OfType<Border>().ToList();
        return chips.Count>0 && chips.All(chip=>chip.Child is TextBlock text &&
            cover.Contains(Box(chip)) && !Box(chip).IntersectsWith(Box(Info)) &&
            !Box(chip).IntersectsWith(Box(SavedMark)) && text.ActualWidth+1>=text.DesiredSize.Width &&
            chips.All(b=>b==chip || !Box(b).IntersectsWith(Box(chip))));
    }
    internal void SelectPoster() => Hit.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
    internal void SelectInfo() => Info.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
}

// This class is a detached UserControl. Its name lets us compile FilmTile and
// Appearance against the same owner type without constructing a WPF Window.
public partial class MainWindow : UserControl
{
    private enum Page { Discover, Library, Saved, History, Results, Options }
    private readonly MovieDesk _desk = new();
    private Profile P => _desk.Profile;
    private Page _page = Page.Discover;
    private readonly List<Film> _focus = [];
    private readonly List<(WrapPanel Panel, bool Wide, Film[] Films)> _shelves = [];
    private int _heroIndex;
    private Film HeroMovie => _focus.Count>0?_focus[_heroIndex]:new Film {Title="Togata"};
    private const string DefaultChannel="典藏";
    private bool HasFeatures => _desk.Features.Count > 0;
    private bool HasOnline => P.Online;
    internal bool Searching => _page==Page.Results;
    private Brush BrushOf(string key) => (Brush)Browse.FindResource(key);

    // Event targets record arguments in memory only. No actual playback, profile
    // writes, window, navigation or platform input is linked.
    private MovieSource? _chosen;
    private QualityMode? _detailsGrade, _preference, _once;
    private UniformGrid? _gradeButtons;
    private TextBlock? _gradeStatus;
    private string _scanNote="";
    private int _linkPresses;
    private void OfflineLink()=>_linkPresses++;
    private static BtTitle[] BtTitles {get;}=[new("离线样片","Offline",2024,
        [new("离线样片","Offline",2024,"","","2160p","YTS",DurationSeconds:6000,GradeMask:15)])];
    private string? _btPicked;
    private int _btVisits;
    private void BtLibrary(string? selectedGrade=null){_btPicked=selectedGrade;_btVisits++;}
    private static IReadOnlyList<Film> VerifiedBtMovies=>[];
    private int _btChecks;
    private void OpenBtCheck()=>_btChecks++;
    private static void StartGradeCheck(bool manual) => throw new NotSupportedException();
    private string? _collection;
    private bool _checkingSearch, _changing, _started;
    private string _query="";
    private readonly DelayProbe _delay=new();
    private sealed class DelayProbe
    {
        public bool Pending;
        public void Start()=>Pending=true;
        public void Stop()=>Pending=false;
    }
    private void Navigate(Page page)
    {
        if(!_checkingSearch)throw new NotSupportedException();
        ChangePage(page,false);
        if(page!=Page.Results){SetQuery("");_query="";}
        BuildNavigation();
    }
    private void CloseBtBrowser() { BtWorkspace.Content=null; }
    private void StopSearch() { }
    private void Submit(string text)=>BeginSearch(text,true,false);
    private void BeginSearch(string text,bool explicitSubmit,bool preview)
    {
        _delay.Stop();
        Navigate(Page.Results);
        _query=text;_previewing=preview;
    }
    private static void OpenPanel() => throw new NotSupportedException();
    private static void HideDrawer() => throw new NotSupportedException();
    private static void AbortMatch() { }
    private void ApplySources(IEnumerable<string> ids,bool archive) => P.ChooseSites(_desk.AllRules,ids,archive);
    private void ShowDrawer(string title)
    {
        DrawerTitle.Text=title;
        DrawerActions.Content=null;
        DrawerBody.Children.Clear();
        Shade.Visibility=Visibility.Visible;
    }
    private void SetQuality(QualityMode mode,bool picked=true) => _preference=mode;
    private static void ShowTools() { }
    private static void ShowLooks() => throw new NotSupportedException();
    private int _drawClicks;
    private void ShowDraw() => _drawClicks++;
    private void ShowFrames() { }
    private Task LoadFrame(FrameMark mark,Border border,TextBlock caption) => Task.CompletedTask;
    private void ToggleSaved(Film movie) { P.Toggle(movie);UpdateHeroActions(); }
    private static void ChooseChannel(string channel,string genre="全部类型",string kind="全部片目") => throw new NotSupportedException();
    private void ShowCollection(string filter) => _collection=filter;
    public void FocusFilm(Film film,MovieSource? selected=null) => throw new NotSupportedException();
    public void Details(Film film,QualityMode? shelfGrade=null) => _detailsGrade=shelfGrade;
    public void Play(Film film,MovieSource? selected=null,QualityMode? once=null) => (_chosen,_once)=(selected,once);
}
