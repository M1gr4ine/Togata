namespace Togata.App;

public partial class MainWindow
{
    private IEnumerable<Film> Filtered(IEnumerable<Film> films)
    {
        if (P.FilterGrade is not { } target) return films.Select(_desk.Grades.Current);
        return films.Select(f=>
        {
            var live=_desk.Grades.Resolve(f);
            return QualityPolicy.HasGrade(live,target,_desk.LibraryEligible(live)) ? live :
                _desk.Samples.For(f).Contains(target.Target())?f:null;
        }).OfType<Film>();
    }

    private IEnumerable<Film> RecentGrades => !P.Remember ? [] : Filtered(_desk.Grades.Recent()
        .Where(f=>f.Origin==Origin.Community || f.Sources.Any(s=>s.Provider==Catalog.ArchiveSearch)));

    internal void SetBadges(QualityBadges panel, Film film, QualityMode? once=null, bool large=false)
    {
        var record=_desk.Grades.Resolve(film);
        panel.Update(QualityPolicy.VerifiedGrades(record,_desk.LibraryEligible(record)).Concat(_desk.Samples.For(film))
                .Distinct().OrderDescending().ToArray(),
            once??P.FilterGrade,Material,large);
    }

    private QualityBadges CoverGrades(Film movie,QualityMode? once=null)
    {
        var panel=new QualityBadges {Margin=new Thickness(9,9,6,0)};
        SetBadges(panel,movie,once);
        return panel;
    }

    private void UpdateCoverGrades(Film movie)
    {
        if(_page==Page.Discover && _focus.Count>0 && HeroMovie.Identity==movie.Identity)
        {
            SetBadges(HeroQuality,HeroMovie,large:true);
            if(Look is "dusk" or "poster" && _featureBadges!=null)
                SetBadges(_featureBadges,HeroMovie,large:true);
            RefreshCoverAfterLayout();
        }
        var visible=_page==Page.Discover?_shelves.SelectMany(s=>s.Panel.Children.OfType<FilmTile>()):
            Movies.Children.OfType<FilmTile>();
        foreach(var tile in visible)
            if(tile.Movie.Identity==movie.Identity) tile.RefreshGrades();
    }

    private void GradeShelves()
    {
        var matches=GradeMovies(P.Quality).OrderByDescending(f=>f.HasAudio)
            .ThenByDescending(f=>f.Subtitles.Length>0).ToArray();
        AddShelf("已核实的在线影片",matches.Where(f=>f.Origin==Origin.Community),false,()=>ShowCollection(P.Quality.Title()));
        AddShelf("近年长片 · "+P.Quality.Title(),_desk.ForeignFilms.Where(Catalog.RecentMovie),false,()=>ChooseChannel("外网",kind:"近年长片"));
        AddShelf("外网 · 电影与纪录片",_desk.ForeignFilms.Where(f=>!Catalog.RecentMovie(f)),false,()=>ChooseChannel("外网"));
        AddShelf(P.Quality.Title()+" 长片",matches.Where(f=>f.DurationSeconds>=2400),true,()=>ShowCollection("长片"));
        AddShelf(P.Quality.Title()+" 中篇",matches.Where(f=>f.DurationSeconds is >=900 and <2400),true,()=>ShowCollection("中篇"));
        AddShelf("本机与片单",P.Imports,true,()=>ShowCollection("本机与片单"));
        if(_shelves.Count==0)
        {
            var notice=Label("暂时没有已核实的 "+P.Quality.Title()+" 影片。可搜片名核对在线片源。","Small",true);
            notice.Margin=new Thickness(0,FullBleed?92:16,0,10);
            Shelves.Children.Add(notice);
            var clear=ActionButton("显示全部画质",()=>SetQuality(QualityMode.Hd,false),"Secondary");
            clear.HorizontalAlignment=HorizontalAlignment.Left;
            Shelves.Children.Add(clear);
        }
    }
}
