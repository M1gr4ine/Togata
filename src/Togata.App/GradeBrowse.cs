namespace Togata.App;

public partial class MainWindow
{
    private IEnumerable<Film> Filtered(IEnumerable<Film> films)
    {
        if (P.FilterGrade is not { } target) return films.Select(_desk.Grades.Current);
        return films.Select(_desk.Grades.Resolve).Where(f=>!f.Indexed &&
            QualityPolicy.HasGrade(f,target,_desk.Eligible(f)));
    }

    private IEnumerable<Film> RecentGrades => !P.Remember ? [] : Filtered(_desk.Grades.Recent()
        .Where(f=>f.Origin==Origin.Community || f.Sources.Any(s=>s.Provider==Catalog.ArchiveSearch)));

    internal void SetBadges(QualityBadges panel, Film film, QualityMode? once=null, bool large=false)
    {
        var record=_desk.Grades.Resolve(film);
        panel.Update(record.Indexed ? [] : QualityPolicy.VerifiedGrades(record,_desk.Eligible(record)),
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
            SetBadges(HeroQuality,HeroMovie,large:true);
        var visible=_page==Page.Discover?_shelves.SelectMany(s=>s.Panel.Children.OfType<FilmTile>()):
            Movies.Children.OfType<FilmTile>();
        foreach(var tile in visible)
            if(tile.Movie.Identity==movie.Identity) tile.RefreshGrades();
    }

    private void GradeShelves()
    {
        var matches=Filtered(_desk.Films).OrderByDescending(f=>f.HasAudio)
            .ThenByDescending(f=>f.Subtitles.Length>0).ToArray();
        AddShelf("已核实的在线影片",RecentGrades,false,()=>ChooseChannel("已核实"));
        AddShelf(P.Quality.Title()+" 长片",matches.Where(f=>f.DurationSeconds>=2400),true,()=>ShowCollection("长片"));
        AddShelf(P.Quality.Title()+" 短片",matches.Where(f=>f.DurationSeconds is >0 and <2400),true,()=>ShowCollection("短片"));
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
