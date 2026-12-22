"""Compile the checked-in Discover view without constructing its Window or services."""
import json
import re
import unicodedata
from pathlib import Path
import sys
import xml.etree.ElementTree as et
from urllib.parse import urlsplit

root = Path(__file__).resolve().parents[2]
app = root / "src/Togata.App"
content = root / "content"
out = Path(sys.argv[1])
if not out.name.startswith("offline-"):
    raise ValueError("Expected isolated intermediate directory")
out.mkdir(parents=True, exist_ok=True)


def save(name, text):
    file = out / name
    if not file.exists() or file.read_text(encoding="utf-8") != text:
        file.write_text(text, encoding="utf-8", newline="\n")


# The fixture has no video addresses, feature catalogue, rules, profiles or media.
project = et.parse(Path(__file__).with_name("Togata.Layout.Specs.csproj"))
stills = [s for row in project.iter("ClassicStill") for s in row.attrib["Include"].split(";")]
if len(set(stills)) != 16 or not all(re.fullmatch("[a-z0-9-]+", s) for s in stills):
    raise ValueError("Review local stills")
classics = json.loads((content / "classics.json").read_text(encoding="utf-8-sig"))
fixtures = []
for key in stills:
    poster = f"images/classics/{key}.jpg"
    film, = (f for f in classics if f["poster"] == poster)
    if not (content / poster).is_file() or film["durationSeconds"] < 900:
        raise ValueError("Missing still or short film " + key)
    if "Internet Archive" not in film["credit"] or not re.search("Public Domain|CC0", film["credit"]):
        raise ValueError("Check attribution for " + key)
    item = {k: film[k] for k in ("id", "title", "originalTitle", "year", "genres", "director",
                                  "durationSeconds", "description", "poster")}
    item["credit"] = re.split(r" · https?://", film["credit"])[0]
    item["sources"] = [dict(width=int(s.get("width", 0)), height=int(s["height"]), measured=True,
                            durationSeconds=int(s.get("durationSeconds", film["durationSeconds"]))) for s in film["sources"]]
    fixtures.append(item)
if "://" in json.dumps(fixtures):
    raise ValueError("No external addresses allowed")
save("films.json", json.dumps(fixtures, ensure_ascii=False, indent=2))
# Three locally bundled stills for the new home layouts. Strip all addresses and media.
forma_ids = ("charge", "wing-it", "spring")
source_films = json.loads((content / "films.json").read_text(encoding="utf-8-sig"))
forma = []
for key in forma_ids:
    film, = (f for f in source_films if f["id"] == key)
    item = {k: film[k] for k in ("id", "title", "originalTitle", "year", "genres", "director", "durationSeconds", "description", "poster", "backdrop")}
    if any(not re.fullmatch(r"images/[a-z0-9-]+\.jpg", item[k]) or not (content / item[k]).is_file() for k in ("poster", "backdrop")):
        raise ValueError("Unexpected local feature artwork")
    item["credit"] = re.split(r" · https?://", film["credit"])[0]
    item["sources"] = [dict(width=int(s.get("width", 0)), height=int(s.get("height", 0)), measured=True) for s in film["sources"]]
    forma.append(item)
if "://" in json.dumps(forma):
    raise ValueError("No external addresses allowed in feature fixture")
save("forma-films.json", json.dumps(forma, ensure_ascii=False, indent=2))

# Only integers and a measurement flag are needed to exercise real shelf counts.
# Do not embed media URLs or retrieve any catalogue images in the layout test.
tiers = []
identities = {}
for source in ("films", "classics", "commons", "modern"):
    movies = json.loads((content / (source + ".json")).read_text(encoding="utf-8-sig"))
    for film in movies:
        title = unicodedata.normalize("NFKC", film["title"]).lower()
        identity = ("".join(c for c in title if c.isalpha() or c.isdecimal()), film["year"])
        number = identities.setdefault(identity, len(identities))
        tiers.append(dict(id=f"fixture-{number}", durationSeconds=int(film["durationSeconds"]), sources=[
            dict(width=int(s.get("width", 0)), height=int(s.get("height", 0)), measured=True,
                 durationSeconds=int(s.get("durationSeconds", film["durationSeconds"])))
            for s in film["sources"]]))
save("tiers.json", json.dumps(tiers))

# Only public labels, hosts and counts are used by the detached view.
index = json.loads((content / "site-index.json").read_text(encoding="utf-8-sig"))
counts = {item["url"]: len(item["films"]) for item in index}
rules = json.loads((content / "sources.json").read_text(encoding="utf-8-sig"))
foreign = {name: sum(f["durationSeconds"] >= 900 for f in json.loads(
    (content / f"stations/{name}.json").read_text(encoding="utf-8-sig"))) for name in ("documentaries", "world", "nasa")}
foreign["recent"] = sum(len(json.loads(p.read_text(encoding="utf-8-sig"))) for p in (content / "stations").glob("recent-*.json"))
save("stations.json", json.dumps(dict(foreign=foreign, rows=[
    dict(label=r["name"], host=urlsplit(r["url"]).hostname, count=counts.get(r["url"], 0),
         directory=bool(r.get("indexCategory")), recommended=bool(r.get("recommended")),
         featureOnly=bool(r.get("featureOnly"))) for r in rules
]), ensure_ascii=False))

p = "http://schemas.microsoft.com/winfx/2006/xaml/presentation"
x = "http://schemas.microsoft.com/winfx/2006/xaml"
et.register_namespace("", p)
et.register_namespace("x", x)
et.register_namespace("local", "clr-namespace:Togata.App")
styles = et.parse(app / "App.xaml").getroot().find(f"{{{p}}}Application.Resources")
styles.tag = f"{{{p}}}ResourceDictionary"
window = et.parse(app / "MainWindow.xaml").getroot()
view = et.Element(f"{{{p}}}UserControl", {f"{{{x}}}Class": "Togata.App.MainWindow"})
for name in ("Background", "Foreground", "FontFamily", "FontSize", "UseLayoutRounding",
             "TextOptions.TextFormattingMode", "TextOptions.TextRenderingMode"):
    view.set(name, window.attrib[name])
view.set("HorizontalContentAlignment", "Stretch")
view.set("VerticalContentAlignment", "Stretch")
browse = next(e for e in window.iter() if e.get(f"{{{x}}}Name") == "Browse")
view.append(browse)
for element in view.iter():
    for event in ("Click", "MouseLeftButtonDown", "TextChanged", "PreviewKeyDown", "GotKeyboardFocus",
                  "LostKeyboardFocus", "SizeChanged"):
        element.attrib.pop(event, None)
    if "UriSource" in element.attrib:
        if element.get("UriSource") != "Assets/Eri.png":
            raise ValueError("Unexpected image in markup")
        element.set("UriSource", "pack://application:,,,/Togata.Layout.Specs;component/Assets/Logo.png")
for page in (view, styles, et.parse(app / "FilmTile.xaml").getroot()):
    for element in page.iter():
        if element.tag.rsplit("}", 1)[-1] in ("Window", "PlayerPane", "MediaElement", "WebBrowser", "Popup"):
            raise ValueError("Unexpected native host")
        for attr, value in element.attrib.items():
            if attr in ("Source", "UriSource") and not value.startswith(("pack://application:,,,/", "{")):
                raise ValueError("Only packaged resources are permitted")
save("Home.xaml", et.tostring(view, encoding="unicode"))
save("Styles.xaml", et.tostring(styles, encoding="unicode"))

# Pull the actual layout methods on each build. Exact boundary checks intentionally
# fail closed when the production code changes instead of rendering stale duplicates.
source = (app / "MainWindow.xaml.cs").read_text(encoding="utf-8-sig")
look = (app / "Appearance.cs").read_text(encoding="utf-8-sig")
picker = (app / "QualityPicker.cs").read_text(encoding="utf-8-sig")
check = (app / "GradeCheck.cs").read_text(encoding="utf-8-sig")
stations = (app / "SourcePicker.cs").read_text(encoding="utf-8-sig")
drawer = (app / "DetailsAndSettings.cs").read_text(encoding="utf-8-sig")


def between(text, first, last):
    if text.count(first) != 1 or text.count(last) != 1:
        raise ValueError(f"Review production source boundaries: {first!r} / {last!r}")
    begin = text.index(first)
    return text[begin:text.index(last, begin)]


home = between(look, "using System.Windows.Controls.Primitives;", "        if(!redraw) return;") + "    }\n"
home += between(look, "    private Button GlyphButton(", "    private void ShowLooks()")
search = (app / "FindAndPlay.cs").read_text(encoding="utf-8-sig")
home += between(search, "    private bool _previewing;", "    private void Submit(string value)")
bt = (app / "BtMovies.cs").read_text(encoding="utf-8-sig")
home += between(bt, "    private void OrdinaryClick(", "    private void BtClick(")
home += between(source, "    private double UsableWidth", "    public MainWindow()")
home += between(source, "    private static Button ActionButton(", "    private void HomeClick(")
# Use real navigation and tile binding in a separate, windowless round-trip fixture.
navigation = between(source, "    private void Navigate(Page page,bool openBt=false)", "    private static bool DeferTiles")
home += navigation.replace("void Navigate(", "void VisitFixturePage(").replace("        HideDrawer();", "        Shade.Visibility=Visibility.Collapsed;")
home += between(source, "    private void CanvasScrollChanged(", "    private void LayoutPage()")
home += between(source, "    private void LayoutMovies()", "    private void EmptyActionClick(")
home += between(source, "    private void RefreshPicks()", "    private string? _loadedHero;")
home += "    private void ResumeHome() => ArrangeCover();\n"
home += "    private void UpdateHero()\n    {\n"
home += between(source, "        HeroFrame.Visibility=Visible(_focus.Count>0 && !Forma);", "        var still=_desk.Pictures.Get")
home += between(source, "        for(int i=0;i<_focus.Count;i++) HeroDots.Children.Add", "        if(!InPlayer)\n        {\n            if (f.Indexed)")
home += "        HeroImage.Source=_desk.Pictures.Read(f.Backdrop.Length>0?f.Backdrop:f.Poster,2240);\n    }\n"
home += between(source, "    private void UpdateHeroActions()", "    private void PlayHero(")
home += between(source, "    private void BuildShelves()", "        if(HasFeatures)\n        {\n            var primary=")
home += between(source, '        AddShelf("外网 · 电影与纪录片"', '        if (HasFeatures) AddShelf("动画长片"')
home += between(source, '        AddShelf("华语经典"', "    private void BuildList()")
home += between(drawer, "    private void Divider()", "    private TextBox Input(")
home += between(picker, "    private void ShowQuality()", "    private UniformGrid QualityBar(")
home += between(check, "    private IReadOnlyList<Film> GradeMovies(", "    private void StopGradeCheck()")
choices = between(stations, "    private void ChooseSources()", "    private void ApplySources(")
choices, links = re.subn(r'OpenWebsite\("https://[^"]+"\)', 'OfflineLink()', choices)
if links != 2 or "://" in choices:
    raise ValueError("Review external links in picker")
home += choices
home += "}\n"
for forbidden in ("_desk.Save", "_desk.Warm", "WindowInterop", "SystemParameters", "HttpClient", "Network.",
                  "Dispatcher.", "Application.Run", "MessageBox", "Process.", ".Show(", ".Activate(", "DllImport"):
    if forbidden in home:
        raise ValueError("Review unexpected behavior: " + forbidden)
save("HomeMethods.cs", "#nullable enable\n" + home)
