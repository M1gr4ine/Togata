"""Compile the checked-in Discover view without constructing its Window or services."""
import json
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
ids = set(("charge spring singularity sprite-fright dailydweebs wing-it big-buck-bunny "
           "tears-of-steel sintel cosmos-laundromat coffee-run caminandes-3 glass-half "
           "caminandes-2 hero elephants-dream").split())
fixtures = []
for film in json.loads((content / "films.json").read_text(encoding="utf-8-sig")):
    key = film["id"]
    if key not in ids:
        continue
    if "CC BY" not in film["credit"] or "Blender" not in film["credit"]:
        raise ValueError("Check attribution for " + key)
    item = {k: film[k] for k in ("id", "title", "originalTitle", "year", "genres", "director",
                                  "durationSeconds", "description", "credit", "poster", "backdrop")}
    if (item["poster"], item["backdrop"]) != (f"images/{key}-poster.jpg", f"images/{key}.jpg"):
        raise ValueError("Only known local studio stills are permitted")
    item["sources"] = [{"width": s.get("width", 0), "height": s["height"], "measured": True} for s in film["sources"]]
    fixtures.append(item)
images = {f"{k}{suffix}.jpg" for k in ids for suffix in ("", "-poster")}
if {p.name for p in (content / "images").glob("*.jpg")} != images or len(fixtures) != len(ids):
    raise ValueError("Review changed stills and catalogue before publication")
save("films.json", json.dumps(fixtures, ensure_ascii=False, indent=2))

# Only integers and a measurement flag are needed to exercise real shelf counts.
# Do not embed media URLs or retrieve any catalogue images in the layout test.
tiers = []
for source in ("films", "classics", "commons", "modern"):
    movies = json.loads((content / (source + ".json")).read_text(encoding="utf-8-sig"))
    for film in movies:
        tiers.append(dict(durationSeconds=int(film["durationSeconds"]), sources=[
            dict(width=int(s.get("width", 0)), height=int(s.get("height", 0)), measured=True,
                 durationSeconds=int(s.get("durationSeconds", film["durationSeconds"])))
            for s in film["sources"]]))
save("tiers.json", json.dumps(tiers))

# Only public labels, hosts and counts are used by the detached view.
index = json.loads((content / "site-index.json").read_text(encoding="utf-8-sig"))
counts = {item["url"]: len(item["films"]) for item in index}
rules = json.loads((content / "sources.json").read_text(encoding="utf-8-sig"))
agency = json.loads((content / "stations/nasa.json").read_text(encoding="utf-8-sig"))
save("stations.json", json.dumps(dict(nasa=len(agency), rows=[
    dict(label=r["name"], host=urlsplit(r["url"]).hostname, count=counts.get(r["url"], 0)) for r in rules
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
                  "LostKeyboardFocus", "ScrollChanged", "SizeChanged"):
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
stations = (app / "SourcePicker.cs").read_text(encoding="utf-8-sig")
drawer = (app / "DetailsAndSettings.cs").read_text(encoding="utf-8-sig")


def between(text, first, last):
    if text.count(first) != 1 or text.count(last) != 1:
        raise ValueError(f"Review production source boundaries: {first!r} / {last!r}")
    begin = text.index(first)
    return text[begin:text.index(last, begin)]


home = between(look, "using System.Windows.Controls.Primitives;", "        if(!redraw) return;") + "    }\n"
home += between(look, "    private Button GlyphButton(", "    private void ShowLooks()")
home += between(source, "    private double UsableWidth", "    public MainWindow()")
home += between(source, "    private static Button ActionButton(", "    private void HomeClick(")
home += between(source, "    private void RefreshPicks()", "    private async void UpdateHero()")
home += "    private void UpdateHero()\n    {\n"
home += between(source, "        HeroFrame.Visibility=Visible(_focus.Count>0);", "        var still=_desk.Pictures.Get")
home += between(source, "        for(int i=0;i<_focus.Count;i++) HeroDots.Children.Add", "        if(!InPlayer)\n        {\n            if (f.Indexed)")
home += "        HeroImage.Source=_desk.Pictures.Read(f.Backdrop,2240);\n    }\n"
home += between(source, "    private void UpdateHeroActions()", "    private void PlayHero(")
home += between(source, "    private void BuildShelves()", "        var classics=_desk.Films.Where(")
home += between(source, '        AddShelf("超高清放映"', '        if (HasFeatures) AddShelf("动画长片"')
home += between(source, '        AddShelf("短片"', '        AddShelf("华语经典"') + "    }\n"
home += between(source, "    private void AddShelf(", "    private IEnumerable<Film> BrowseMovies")
home += between(drawer, "    private void Divider()", "    private TextBox Input(")
home += between(picker, "    private void ShowQuality()", "    private UniformGrid QualityBar(")
home += between(stations, "    private void ChooseSources()", "    private void ApplySources(")
home += "}\n"
for forbidden in ("_desk.Save", "_desk.Warm", "WindowInterop", "SystemParameters", "HttpClient", "Network.",
                  "Dispatcher.", "Application.Run", "MessageBox", "Process.", ".Show(", ".Activate(", "DllImport"):
    if forbidden in home:
        raise ValueError("Review unexpected behavior: " + forbidden)
save("HomeMethods.cs", "#nullable enable\n" + home)
