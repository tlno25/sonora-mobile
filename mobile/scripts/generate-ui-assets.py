"""Generate platform resources directly from the upstream icon packs.

Run on CI with the rest of the mobile build. Source SVGs stay in assets/icons.
"""
from pathlib import Path
import json
import re
import shutil
import math
import struct
import zlib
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
    if kind == "ellipse":
        x,y,rx,ry = n("cx"),n("cy"),n("rx"),n("ry")
        return f"M{x-rx},{y} A{rx},{ry} 0 1,0 {x+rx},{y} A{rx},{ry} 0 1,0 {x-rx},{y} Z"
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

def vector(source, target, size=24):
    svg = ET.fromstring(source)
    out = ET.Element("vector", {a("width"):f"{size}dp",a("height"):f"{size}dp",a("viewportWidth"):svg.get("width","24"),a("viewportHeight"):svg.get("height","24")})
    style_keys = ("fill","stroke","stroke-width","stroke-linecap","stroke-linejoin","fill-rule","fill-opacity","stroke-opacity","opacity")
    def emit(element, parent, inherited):
        style = dict(inherited)
        style.update({key:element.attrib[key] for key in style_keys if key in element.attrib})
        kind = element.tag.split("}")[-1]
        transform = element.get("transform")
        if transform:
            if transform != "translate(24 0) scale(-1 1)":
                raise ValueError(f"Unsupported transform {transform}")
            parent = ET.SubElement(parent,"group",{a("translateX"):"24",a("scaleX"):"-1"})
        if kind in ("svg","g"):
            for child in element:
                emit(child,parent,style)
            return
        fill = style.get("fill","none")
        stroke = style.get("stroke","none")
        attrs = {a("pathData"):path_data(element),a("fillColor"):"#00000000" if fill=="none" else ("#FFFFFFFF" if fill=="white" else "#FF000000")}
        if style.get("fill-rule") == "evenodd":
            attrs[a("fillType")] = "evenOdd"
        if stroke != "none":
            attrs.update({a("strokeColor"):"#FF000000",a("strokeWidth"):style.get("stroke-width","2"),
                a("strokeLineCap"):style.get("stroke-linecap","round"),
                a("strokeLineJoin"):style.get("stroke-linejoin","round")})
        for prefix, key in (("fill","fill-opacity"),("stroke","stroke-opacity")):
            if key in style or "opacity" in style:
                attrs[a(prefix+"Alpha")] = str(float(style.get(key,"1"))*float(style.get("opacity","1")))
        ET.SubElement(parent,"path",attrs)
    emit(svg,out,{})
    ET.ElementTree(out).write(target,encoding="utf-8",xml_declaration=True)

def ios_asset(source, directory):
    directory.mkdir(parents=True,exist_ok=True)
    (directory/"icon.svg").write_text(source.replace("currentColor","#000000"))
    (directory/"Contents.json").write_text(json.dumps({"images":[{"filename":"icon.svg","idiom":"universal"}],"info":{"author":"xcode","version":1},"properties":{"preserves-vector-representation":True,"template-rendering-intent":"template"}}))

def app_icon_png(source, target):
    """The upstream icon is an opaque white square and five round black bars.
    Render its actual SVG coordinates to a 1024px RGB PNG without extra packages."""
    svg = ET.fromstring(source)
    width = float(svg.attrib["width"])
    bars = []
    for element in svg:
        if element.tag.endswith("}path"):
            x, top, bottom = map(float, re.findall(r"[0-9.]+", element.attrib["d"]))
            radius = float(element.attrib["stroke-width"]) / 2
            bars.append((x, top, bottom, radius))
    if len(bars) != 5:
        raise ValueError("Unexpected upstream app icon")
    size = 1024
    scale = width / size
    rows = bytearray()
    for y in range(size):
        rows.append(0)
        py = (y+0.5)*scale
        row = bytearray([255]) * (size*3)
        for x,top,bottom,radius in bars:
            dy = max(top-py, py-bottom, 0)
            if dy > radius+scale:
                continue
            for ix in range(max(0,int((x-radius)/scale)-2),min(size,int((x+radius)/scale)+3)):
                px=(ix+0.5)*scale
                distance=math.hypot(px-x,dy)
                coverage=max(0,min(1,(radius-distance)/scale+0.5))
                gray=round(255*(1-coverage))
                row[ix*3:ix*3+3]=bytes((gray,gray,gray))
        rows.extend(row)
    def chunk(kind,data):
        return struct.pack(">I",len(data))+kind+data+struct.pack(">I",zlib.crc32(kind+data))
    target.write_bytes(b"\x89PNG\r\n\x1a\n"+chunk(b"IHDR",struct.pack(">IIBBBBB",size,size,8,2,0,0,0))
                       +chunk(b"IDAT",zlib.compress(rows,9))+chunk(b"IEND",b""))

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
for pack in ("lucide","iconoir","remix","solar"):
    for name in names:
        original = "rotate-ccw-clock" if name == "history" else name
        asset = root/"assets/icons"/pack/f"{original}.svg"
        if not asset.exists():
            # Match desktop fallback when the selected pack has no override.
            asset = root/"assets/icons/lucide"/f"{original}.svg"
        source = asset.read_text()
        key = "sonora_"+("" if pack=="lucide" else pack+"_")+name.replace("-","_")
        if platform == "android":
            vector(source,dest/f"{key}.xml")
        else:
            ios_asset(source,dest/f"{key}.imageset")
source = (root/"assets/icons/common/sonora.svg").read_text()
if platform == "android":
    vector(source,dest/"sonora_brand.xml")
    vector((root/"assets/icon.svg").read_text(),dest/"sonora_app_icon.xml",size=64)
    fonts = root/"mobile/android/app/src/main/res/font"
    fonts.mkdir(parents=True,exist_ok=True)
    for style in ("Regular","Medium","SemiBold","Bold"):
        shutil.copyfile(root/"assets/fonts"/f"Inter-{style}.ttf", fonts/f"sonora_inter_{style.lower()}.ttf")
else:
    ios_asset(source,dest/"sonora_brand.imageset")
    appicon = dest/"AppIcon.appiconset"
    appicon.mkdir(parents=True,exist_ok=True)
    app_icon_png((root/"assets/icon.svg").read_text(),appicon/"AppIcon.png")
    (appicon/"Contents.json").write_text(json.dumps({"images":[{"filename":"AppIcon.png","idiom":"universal","platform":"ios","size":"1024x1024"}],"info":{"author":"xcode","version":1}}))
