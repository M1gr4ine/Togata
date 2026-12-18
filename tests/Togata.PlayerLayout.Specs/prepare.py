"""Build a detached PlayerPane from checked-in WPF markup. No playback or window code."""
from pathlib import Path
import re
import sys
import xml.etree.ElementTree as et

app = Path(__file__).resolve().parents[2] / "src/Togata.App"
out = Path(sys.argv[1])
if not out.name.startswith("offline-"):
    raise ValueError("Expected isolated intermediate directory")
out.mkdir(exist_ok=True, parents=True)


def write(name, data):
    path = out / name
    if not path.exists() or path.read_text(encoding="utf-8") != data:
        path.write_text(data, encoding="utf-8", newline="\n")


p = "http://schemas.microsoft.com/winfx/2006/xaml/presentation"
x = "http://schemas.microsoft.com/winfx/2006/xaml"
local = "clr-namespace:Togata.App"
for prefix, space in [("", p), ("x", x), ("local", local)]:
    et.register_namespace(prefix, space)

styles = et.parse(app / "App.xaml").getroot().find(f"{{{p}}}Application.Resources")
styles.tag = f"{{{p}}}ResourceDictionary"
pane = et.parse(app / "PlayerPane.xaml").getroot()
window = et.parse(app / "MainWindow.xaml").getroot()
for name in ("FontSize", "UseLayoutRounding", "TextOptions.TextFormattingMode", "TextOptions.TextRenderingMode"):
    pane.attrib.setdefault(name, window.attrib[name])

replaced = []
for element in pane.iter():
    name = element.get(f"{{{x}}}Name")
    if element.tag == f"{{{local}}}VideoSurface" and name == "Surface":
        element.tag = f"{{{p}}}Image"
        element.set("Stretch", "Uniform")
        element.set("RenderOptions.BitmapScalingMode", "HighQuality")
        replaced.append(name)
    if element.tag == f"{{{p}}}Popup" and name == "Sheet":
        # Keep the original child tree, but never instantiate a real Popup.
        element.tag = f"{{{local}}}StaticSheet"
        element.attrib = {f"{{{x}}}Name": name, "Visibility": "Collapsed"}
        replaced.append(name)
    for attr in list(element.attrib):
        if re.fullmatch(r"(?:Preview)?(?:Mouse\w+|Click|KeyDown|KeyUp|ValueChanged|LostMouseCapture|"
                        r"Loaded|Unloaded|SizeChanged|IsVisibleChanged|GotKeyboardFocus|LostKeyboardFocus)", attr):
            del element.attrib[attr]
if sorted(replaced) != ["Sheet", "Surface"]:
    raise ValueError("Review changed player markup")
for tree in (pane, styles):
    for element in tree.iter():
        if element.tag.split("}")[-1] in ("Window", "Popup", "MediaElement", "VideoSurface", "WebBrowser", "HwndHost"):
            raise ValueError("Unexpected native host")
        for attr, value in element.attrib.items():
            if attr in ("Source", "UriSource") and not value.startswith("{"):
                raise ValueError("Unexpected external resource")
write("PlayerPane.xaml", et.tostring(pane, encoding="unicode"))
write("Styles.xaml", et.tostring(styles, encoding="unicode"))

chrome = (app / "PlayerChrome.cs").read_text(encoding="utf-8-sig")
for forbidden in ("IsOpen=true", "_desk.", "_owner.", "_engine", "SystemParameters", "HttpClient",
                  "Application.Run", "MessageBox", "Process.", ".Show(", ".Activate(", "DllImport"):
    if forbidden in re.sub(r"\s+", "", chrome):
        raise ValueError("Review unexpected dependency: " + forbidden)
