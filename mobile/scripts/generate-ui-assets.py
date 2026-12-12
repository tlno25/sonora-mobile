"""Generate platform resources directly from the upstream Lucide icon pack.

Run on CI with the rest of the mobile build. Source SVGs stay in assets/icons.
"""
from pathlib import Path
import json
import re
import shutil
import sys
import xml.etree.ElementTree as ET

root = Path(__file__).resolve().parents[2]
names = ("house", "search", "library-big", "music", "disc-3", "user-round",
         "list-music", "heart", "heart-filled", "plus", "ellipsis",
         "play-filled", "pause-filled", "skip-back", "skip-forward",
         "shuffle", "repeat", "repeat-one", "chevron-left", "chevron-up", "settings",
         "panel-left-open", "panel-right-open", "radio", "history")
android_ns = "http://schemas.android.com/apk/res/android"
ET.register_namespace("android", android_ns)

def a(name):
    return f"{{{android_ns}}}{name}"

def path_data(element):
    kind = element.tag.split("}")[-1]
    def n(key, default=0):
        return float(element.get(key, default))
    if kind == "path":
        return element.attrib["d"]
    if kind == "circle":
        x,y,r = n("cx"),n("cy"),n("r")
        return f"M{x-r},{y} A{r},{r} 0 1,0 {x+r},{y} A{r},{r} 0 1,0 {x-r},{y} Z"
    if kind == "line":
        return f'M{n("x1")},{n("y1")} L{n("x2")},{n("y2")}'
    if kind in ("polygon","polyline"):
        coords = re.findall(r"-?(?:\d+(?:\.\d*)?|\.\d+)", element.attrib["points"])
        return "M" + " L".join(",".join(coords[i:i+2]) for i in range(0,len(coords),2)) + (" Z" if kind=="polygon" else "")
    if kind == "rect":
        x,y,w,h = n("x"),n("y"),n("width"),n("height")
        rx = min(n("rx"),w/2,h/2)
        if rx == 0:
            return f"M{x},{y} h{w} v{h} h{-w} Z"
        return (f"M{x+rx},{y} H{x+w-rx} A{rx},{rx} 0 0,1 {x+w},{y+rx} "
                f"V{y+h-rx} A{rx},{rx} 0 0,1 {x+w-rx},{y+h} "
                f"H{x+rx} A{rx},{rx} 0 0,1 {x},{y+h-rx} V{y+rx} A{rx},{rx} 0 0,1 {x+rx},{y} Z")
    raise ValueError(f"Unsupported SVG element {kind}")

def vector(source, target):
    svg = ET.fromstring(source)
    out = ET.Element("vector", {a("width"):"24dp",a("height"):"24dp",a("viewportWidth"):"24",a("viewportHeight"):"24"})
    for element in svg:
        fill = element.get("fill", svg.get("fill","none"))
        stroke = element.get("stroke",svg.get("stroke","none"))
        attrs = {a("pathData"):path_data(element),a("fillColor"):"#00000000" if fill=="none" else "#FF000000"}
        if stroke != "none":
            attrs.update({a("strokeColor"):"#FF000000",a("strokeWidth"):element.get("stroke-width",svg.get("stroke-width","2")),a("strokeLineCap"):"round",a("strokeLineJoin"):"round"})
        ET.SubElement(out,"path",attrs)
    ET.ElementTree(out).write(target,encoding="utf-8",xml_declaration=True)

def ios_asset(source, directory):
    directory.mkdir(parents=True,exist_ok=True)
    (directory/"icon.svg").write_text(source.replace("currentColor","#000000"))
    (directory/"Contents.json").write_text(json.dumps({"images":[{"filename":"icon.svg","idiom":"universal"}],"info":{"author":"xcode","version":1},"properties":{"preserves-vector-representation":True,"template-rendering-intent":"template"}}))

platform = sys.argv[1]
if platform == "android":
    dest = root/"mobile/android/app/src/main/res/drawable"
    dest.mkdir(parents=True,exist_ok=True)
elif platform == "ios":
    dest = root/"mobile/ios/Generated/Bindings/SonoraIcons.xcassets"
    dest.mkdir(parents=True,exist_ok=True)
    (dest/"Contents.json").write_text('{"info":{"author":"xcode","version":1}}')
else:
    raise SystemExit("Expected android or ios")
for name in names:
    original = "rotate-ccw-clock" if name == "history" else name
    source = (root/"assets/icons/lucide"/f"{original}.svg").read_text()
    key = "sonora_"+name.replace("-","_")
    if platform == "android":
        vector(source,dest/f"{key}.xml")
    else:
        ios_asset(source,dest/f"{key}.imageset")
source = (root/"assets/icons/common/sonora.svg").read_text()
if platform == "android":
    vector(source,dest/"sonora_brand.xml")
    fonts = root/"mobile/android/app/src/main/res/font"
    fonts.mkdir(parents=True,exist_ok=True)
    for style in ("Regular","Medium","SemiBold","Bold"):
        shutil.copyfile(root/"assets/fonts"/f"Inter-{style}.ttf", fonts/f"sonora_inter_{style.lower()}.ttf")
else:
    ios_asset(source,dest/"sonora_brand.imageset")
