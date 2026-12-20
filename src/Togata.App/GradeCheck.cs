using System.Windows.Automation;
using System.Windows.Controls.Primitives;

namespace Togata.App;

public partial class MainWindow
{
    private CancellationTokenSource? _gradeScan;
    private UniformGrid? _gradeButtons;
    private TextBlock? _gradeStatus;
    private int _gradeOffset;
    private string _scanNote="";

    private IReadOnlyList<Film> GradeMovies(QualityMode grade) =>
        _desk.Samples.Shelf(grade,(P.Remember?_desk.PublicFilms.Concat(_desk.Grades.Recent()):_desk.PublicFilms)
            .Concat(VerifiedBtMovies),_desk.LibraryEligible);

    private void UpdateGradeCounts()
    {
        if (_gradeButtons==null || !DrawerBody.Children.Contains(_gradeButtons)) return;
        foreach(var button in _gradeButtons.Children.OfType<Button>())
        {
            if (button.Tag is not QualityMode grade) continue;
            int count=GradeMovies(grade).Count;
            button.IsEnabled=count>0;
            button.Content=$"{grade.Title()}   ·   {count} 部";
            AutomationProperties.SetName(button,$"浏览 {grade.Title()} 片单，{count} 部");
        }
        if (_gradeStatus==null) return;
        _gradeStatus.Text=_scanNote;
        _gradeStatus.Visibility=Visible(_scanNote.Length>0);
    }

    private void StopGradeCheck()
    {
        _gradeScan?.Cancel();
        _gradeScan=null;
        _scanNote="";
    }

    private async void StartGradeCheck(bool manual=false)
    {
        StopGradeCheck();
        if (_leaving || InPlayer || App.BackgroundCheck || !HasOnline || !manual && !P.Warmup) return;
        var rules=_desk.ActiveRules.OrderByDescending(s=>P.Custom.Any(c=>c.Id==s.Id)).ToArray();
        if (!manual) rules=rules.Where(s=>!_desk.DefaultRules.Contains(s)).ToArray();
        if (rules.Length==0) return;
        using var scan=new CancellationTokenSource(TimeSpan.FromSeconds(65));
        _gradeScan=scan;
        var ct=scan.Token;
        int tested=0;
        var matched=new HashSet<string>();
        int offset=manual?_gradeOffset:0;
        var upgrades=manual?_desk.Samples.UpgradeQueue().ToArray():[];
        if(manual) _gradeOffset=(_gradeOffset+2)%Math.Max(50,upgrades.Length);
        _scanNote="正在核对已选片源…";
        UpdateGradeCounts();
        try
        {
            await Task.Delay(400,ct);
            // Query only a small public sample, never the user's history or search terms.
            foreach(var site in rules.Take(12))
            {
                if(InPlayer || _leaving || !manual && !P.Warmup || tested>=12) break;
                ct.ThrowIfCancellationRequested();
                IEnumerable<Film> candidates;
                if(site.DirectoryOnly)
                    candidates=_desk.Finder.Sites.Browse([site],_desk.Features).Skip(offset);
                else if (_desk.DefaultRules.Contains(site))
                {
                    int skip=offset+tested*2;
                    candidates=upgrades.Length==0?_desk.Features.Skip(20+skip):
                        upgrades.Skip(skip%upgrades.Length).Concat(upgrades.Take(skip%upgrades.Length));
                }
                else
                {
                    var page=new List<Film>();
                    await foreach(var feed in _desk.Index.BrowseAsync([site],"剧情",1+offset%50/20,ct))
                        page.AddRange(feed.Films);
                    candidates=page.Skip(offset%20).Concat(_desk.Features.Skip(offset));
                }
                foreach(var card in candidates.Where(Catalog.Browseable).Take(rules.Length>6?1:2))
                {
                    if(InPlayer || _leaving || !manual && !P.Warmup) break;
                    tested++;
                    await foreach(var movie in _desk.Finder.ResolveAsync(card,[site],ct,2160))
                    {
                        ct.ThrowIfCancellationRequested();
                        if (_gradeScan!=scan || InPlayer || _leaving) return;
                        if(movie.DurationSeconds<3600 || !movie.Sources.Any(s=>s.Verified && s.KnownSize &&
                            s.DurationSeconds>=3600 && Catalog.SameCut(movie.DurationSeconds,s.DurationSeconds)))continue;
                        _desk.Samples.Add(movie,_desk.Eligible(movie));
                        _desk.Grades.Remember(movie);
                        matched.Add(movie.Identity);
                        _scanNote=$"已检查 {tested} 个样本，核实 {matched.Count} 部";
                        UpdateCoverGrades(movie);
                        UpdateGradeCounts();
                    }
                }
            }
        }
        catch(OperationCanceledException) when(ct.IsCancellationRequested) { }
        catch(Exception ex){ App.Log("grade scan "+ex.GetType().Name); }
        finally
        {
            if(_gradeScan==scan)
            {
                _gradeScan=null;
                _scanNote=$"本轮检查 {tested} 个样本，核实 {matched.Count} 部";
                UpdateGradeCounts();
            }
        }
    }
}
