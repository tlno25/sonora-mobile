//! Adapted from Sonora's crates/ui/src/palette.rs and theme.rs.
//! Platform-neutral RGBA sampling, with the upstream hue scoring and tint weights.
use std::f32::consts::TAU;

#[derive(Clone, Copy, Default, Debug)]
struct Hsla { h: f32, s: f32, l: f32, a: f32 }
impl Hsla {
    fn from_rgb(r: u8, g: u8, b: u8) -> Self {
        let (r,g,b)=(r as f32/255.,g as f32/255.,b as f32/255.);
        let high=r.max(g).max(b); let low=r.min(g).min(b);
        let d=high-low; let l=(high+low)/2.;
        let h=if d==0. { 0. } else if high==r { ((g-b)/d).rem_euclid(6.)/6. }
            else if high==g { ((b-r)/d+2.)/6. } else { ((r-g)/d+4.)/6. };
        let s=if d==0. { 0. } else { d/(1.-(2.*l-1.).abs()) };
        Self { h,s,l,a:1. }
    }
    fn hex(hex: u32) -> Self { Self::from_rgb((hex>>16) as u8,(hex>>8) as u8,hex as u8) }
    fn rgb(self) -> [f32;3] {
        let c=(1.-(2.*self.l-1.).abs())*self.s;
        let x=c*(1.-((self.h*6.).rem_euclid(2.)-1.).abs());
        let m=self.l-c/2.;
        let (r,g,b)=match (self.h.rem_euclid(1.)*6.) as u8 {0=>(c,x,0.),1=>(x,c,0.),2=>(0.,c,x),3=>(0.,x,c),4=>(x,0.,c),_=>(c,0.,x)};
        [(r+m).clamp(0.,1.),(g+m).clamp(0.,1.),(b+m).clamp(0.,1.)]
    }
    fn packed(self) -> u32 {
        let [r,g,b]=self.rgb();
        ((r*255.).round() as u32)<<16 | ((g*255.).round() as u32)<<8 | (b*255.).round() as u32
    }
}
#[derive(Clone, Copy, Default)]
struct CoverPalette { primary: Option<Hsla>, secondary: Option<Hsla>, lightness:f32 }
const BINS: usize = 24;
const SAMPLES: usize = 6000;
const MIN_ALPHA: u8 = 128;
const MIN_SATURATION: f32 = 0.14;
/// Dark covers still name their hue: the ambient background and the selection tint both
/// follow near-black art, so the floor sits well below picture grey.
const MIN_LIGHTNESS: f32 = 0.10;
const MAX_LIGHTNESS: f32 = 0.94;
const MIN_SHARE: f32 = 0.01;
/// A peak also needs this much absolute weight, so a lone splash on an
/// otherwise empty image never names a tint no matter the shares.
const MIN_WEIGHT: f32 = 25.;
/// A runner-up hue only counts when it owns this share of the sampled pixels
/// and stands apart from the lead.
const SECONDARY_SHARE: f32 = 0.02;
const SECONDARY_WEIGHT: f32 = 10.;
const SECONDARY_GAP: usize = 3;
const SECONDARY_HUE: f32 = 0.05;
/// A runner-up spread over several bins scores low in any one of them, so a hue also counts when
/// it covers this share of the sampled pixels at this mean saturation or more. A vivid second
/// family passes and a wide muted backdrop does not.
const SECONDARY_SPREAD: f32 = 0.05;
const SECONDARY_VIVID: f32 = 0.35;

#[derive(Clone, Copy, Default)]
struct Bin {
    weight: f32,
    /// How many sampled pixels fell in the bin, whatever their weight.
    count: f32,
    x: f32,
    y: f32,
    saturation: f32,
    lightness: f32,
}

impl Bin {
    fn add(&mut self, color: Hsla, weight: f32) {
        let angle = color.h * TAU;
        self.weight += weight;
        self.count += 1.;
        self.x += angle.cos() * weight;
        self.y += angle.sin() * weight;
        self.saturation += color.s * weight;
        self.lightness += color.l * weight;
    }

    fn merge(&mut self, other: &Self) {
        self.weight += other.weight;
        self.count += other.count;
        self.x += other.x;
        self.y += other.y;
        self.saturation += other.saturation;
        self.lightness += other.lightness;
    }

    fn colour(&self) -> Option<Hsla> {
        (self.weight > 0.).then(|| Hsla {
            h: self.y.atan2(self.x).rem_euclid(TAU) / TAU,
            s: (self.saturation / self.weight).clamp(0., 1.),
            l: (self.lightness / self.weight).clamp(0., 1.),
            a: 1.,
        })
    }
}

fn sampled(pixels: &[u8]) -> CoverPalette {
    let stride = (pixels.len() / 4 / SAMPLES).max(1);
    let mut bins = [Bin::default(); BINS];
    let mut sampled = 0.;
    let mut lightness = 0.;

    for &[red, green, blue, alpha] in pixels.as_chunks::<4>().0.iter().step_by(stride) {
        if alpha < MIN_ALPHA {
            continue;
        }
        sampled += 1.;

        let colour = Hsla::from_rgb(red, green, blue);
        lightness += colour.l;

        if colour.s < MIN_SATURATION || colour.l < MIN_LIGHTNESS || colour.l > MAX_LIGHTNESS {
            continue;
        }

        let index = ((colour.h * BINS as f32) as usize).min(BINS - 1);
        // On a dark cover the little light colour is the accent, not the
        // black around it: weight lifts with lightness so highlights win.
        bins[index].add(colour, colour.s * (0.3 + 0.7 * colour.l));
    }

    let mean = match sampled > 0. {
        true => lightness / sampled,
        false => 0.,
    };

    let peak = (0..BINS).max_by(|&a, &b| score(&bins, a).total_cmp(&score(&bins, b)));
    let primary = peak.filter(|&peak| score(&bins, peak) >= (sampled * MIN_SHARE).max(MIN_WEIGHT));
    let Some(peak) = primary else {
        return CoverPalette {
            lightness: mean,
            ..Default::default()
        };
    };

    let mut cluster = bins[peak];
    cluster.merge(&bins[(peak + BINS - 1) % BINS]);
    cluster.merge(&bins[(peak + 1) % BINS]);
    let primary = cluster.colour();

    let runner = (0..BINS)
        .filter(|&index| {
            let gap = index.abs_diff(peak).min(BINS - index.abs_diff(peak));
            gap >= SECONDARY_GAP
                && (score(&bins, index) >= (sampled * SECONDARY_SHARE).max(SECONDARY_WEIGHT)
                    || vivid(&bins, index, sampled))
        })
        .max_by(|&a, &b| score(&bins, a).total_cmp(&score(&bins, b)));
    let secondary = runner
        .and_then(|index| {
            let mut cluster = bins[index];
            cluster.merge(&bins[(index + BINS - 1) % BINS]);
            cluster.merge(&bins[(index + 1) % BINS]);
            cluster.colour()
        })
        .filter(|colour| {
            primary.is_some_and(|lead| {
                (colour.h - lead.h)
                    .abs()
                    .min(1. - (colour.h - lead.h).abs())
                    >= SECONDARY_HUE
            })
        });

    CoverPalette {
        primary,
        secondary,
        lightness: mean,
    }
}

/// Whether the bin and its two neighbours together cover `SECONDARY_SPREAD` of the `sampled`
/// pixels at a mean saturation of `SECONDARY_VIVID` or more.
fn vivid(bins: &[Bin; BINS], index: usize, sampled: f32) -> bool {
    let mut cluster = bins[index];
    cluster.merge(&bins[(index + BINS - 1) % BINS]);
    cluster.merge(&bins[(index + 1) % BINS]);
    cluster.weight > 0.
        && cluster.count >= sampled * SECONDARY_SPREAD
        && cluster.saturation / cluster.weight >= SECONDARY_VIVID
}

fn score(bins: &[Bin; BINS], index: usize) -> f32 {
    bins[index].weight
        + (bins[(index + BINS - 1) % BINS].weight + bins[(index + 1) % BINS].weight) * 0.5
}


#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct AdaptiveColors {
    pub background: u32, pub foreground:u32, pub sidebar:u32, pub surface:u32,
    pub muted:u32, pub border:u32, pub selected:u32, pub accent:u32, pub on_accent:u32,
}
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct ArtworkTheme { pub light: AdaptiveColors, pub dark: AdaptiveColors }

fn wash(base:Hsla,tint:Hsla,strength:f32)->Hsla {
    Hsla { h:tint.h,s:(base.s+tint.s*strength).min(0.7),..base }
}
fn contrast(a:Hsla,b:Hsla)->f32 {
    fn luminance(c:Hsla)->f32 {
        let [r,g,b]=c.rgb();
        let linear=|v:f32| if v<=0.04045 {v/12.92} else {((v+0.055)/1.055).powf(2.4)};
        0.2126*linear(r)+0.7152*linear(g)+0.0722*linear(b)
    }
    let (a,b)=(luminance(a),luminance(b));
    (a.max(b)+0.05)/(a.min(b)+0.05)
}
fn blend(a:Hsla,b:Hsla,alpha:f32)->Hsla {
    let a=a.rgb(); let b=b.rgb();
    let channel=|i:usize| ((a[i]*(1.-alpha)+b[i]*alpha)*255.).round() as u8;
    Hsla::from_rgb(channel(0),channel(1),channel(2))
}
fn colors(tint:Hsla,dark:bool)->AdaptiveColors {
    let color=|light:u32,night:u32,strength:f32| wash(Hsla::hex(if dark {night}else{light}),tint,strength);
    let bg=color(0xfafafa,0x0b0b0b,0.5);
    let sidebar=color(0xededed,0x070707,0.5);
    let surface=color(0xf5f5f5,0x171717,0.5);
    let border=color(0xd4d4d4,0x262626,0.4);
    let mut fg=color(0x171717,0xfafafa,0.12);
    let mut muted=color(0x5e5e5e,0x919191,0.12);
    let accent=Hsla {h:tint.h,s:tint.s.clamp(0.6,0.85),l:if dark{0.72}else{0.42},a:1.};
    let selection=Hsla {l:if dark{0.44}else{0.5},..accent};
    let selected=blend(bg,selection,0.22);
    let grounds=[bg,sidebar,surface,selected];
    let adjust=|c:&mut Hsla| {
        for _ in 0..201 {
            if grounds.iter().all(|&b| contrast(*c,b)>=4.6) {break;}
            c.l=(c.l+if dark{0.005}else{-0.005}).clamp(0.,1.);
        }
    };
    adjust(&mut muted); adjust(&mut fg);
    let mut on_accent=Hsla {s:tint.s.min(0.25),l:if dark{0.08}else{0.98},..accent};
    if contrast(on_accent,accent)<4.6 {
        let black=Hsla::hex(0); let white=Hsla::hex(0xffffff);
        on_accent=if contrast(black,accent)>contrast(white,accent){black}else{white};
    }
    AdaptiveColors {background:bg.packed(),foreground:fg.packed(),sidebar:sidebar.packed(),surface:surface.packed(),
        muted:muted.packed(),border:border.packed(),selected:selected.packed(),accent:accent.packed(),on_accent:on_accent.packed()}
}

/// Inputs are decoded, straight-alpha RGBA pixels in sRGB. Native platforms
/// downsample to 64x64 before crossing FFI, so this is bounded and cover-local.
#[uniffi::export]
pub fn artwork_theme(rgba:Vec<u8>)->Option<ArtworkTheme> {
    if rgba.len()>65_536 || rgba.len()%4!=0 {return None;}
    let palette=sampled(&rgba);
    palette.primary.map(|tint| ArtworkTheme {light:colors(tint,false),dark:colors(tint,true)})
}
/// Original bundled desktop themes, reduced to the tokens used by both native clients.
#[derive(Clone, Debug, PartialEq, Eq, uniffi::Record)]
pub struct ThemePreset {
    pub id: String,
    pub name: String,
    pub author: String,
    pub dark: bool,
    pub colors: AdaptiveColors,
}

const PRESETS: &[(&str,&str)] = &[
    ("catppuccin/frappe", include_str!("../../../assets/themes/catppuccin/frappe.json")),
    ("catppuccin/latte", include_str!("../../../assets/themes/catppuccin/latte.json")),
    ("catppuccin/macchiato", include_str!("../../../assets/themes/catppuccin/macchiato.json")),
    ("catppuccin/mocha", include_str!("../../../assets/themes/catppuccin/mocha.json")),
    ("dracula", include_str!("../../../assets/themes/dracula.json")),
    ("gruvbox/dark-hard", include_str!("../../../assets/themes/gruvbox/dark-hard.json")),
    ("gruvbox/dark", include_str!("../../../assets/themes/gruvbox/dark.json")),
    ("gruvbox/light-hard", include_str!("../../../assets/themes/gruvbox/light-hard.json")),
    ("gruvbox/light", include_str!("../../../assets/themes/gruvbox/light.json")),
    ("nord", include_str!("../../../assets/themes/nord.json")),
    ("rose-pine/dawn", include_str!("../../../assets/themes/rose-pine/dawn.json")),
    ("rose-pine/main", include_str!("../../../assets/themes/rose-pine/main.json")),
    ("rose-pine/moon", include_str!("../../../assets/themes/rose-pine/moon.json")),
    ("solarized/dark", include_str!("../../../assets/themes/solarized/dark.json")),
    ("solarized/light", include_str!("../../../assets/themes/solarized/light.json")),
];

fn preset_color(theme:&serde_json::Value,key:&str,base:u32)->Option<u32> {
    let raw=theme[key].as_str()?.strip_prefix('#')?;
    let value=u32::from_str_radix(raw,16).ok()?;
    match raw.len() {
        6=>Some(value),
        8=>Some(blend(Hsla::hex(base),Hsla::hex(value>>8),(value&255) as f32/255.).packed()),
        _=>None
    }
}

fn parse_preset(id:&str,source:&str)->Option<ThemePreset> {
    let json:serde_json::Value=serde_json::from_str(source).ok()?;
    let theme=&json["theme"];
    let background=preset_color(theme,"background",0)?;
    let c=|key:&str| preset_color(theme,key,background);
    let dark=Hsla::hex(background).l<0.5;
    Some(ThemePreset {
        id:id.into(),name:json["name"].as_str()?.into(),author:json["author"].as_str().unwrap_or("").into(),dark,
        colors:AdaptiveColors {
            background,foreground:c("foreground")?,sidebar:c("sidebar")?,
            surface:c("secondary")?,muted:c("muted_foreground")?,
            border:c("border")?,selected:c("table_active")?,accent:c("primary")?,
            on_accent:c("primary_foreground")?,
        }
    })
}

#[uniffi::export]
pub fn theme_presets()->Vec<ThemePreset> {
    PRESETS.iter().filter_map(|(id,source)|parse_preset(id,source)).collect()
}

#[cfg(test)]
mod mobile_tests {
    use super::*;
    #[test]
    fn all_upstream_presets_are_available() {
        let presets=theme_presets();
        assert_eq!(presets.len(), PRESETS.len());
        assert_eq!(presets.iter().find(|p|p.id=="nord").unwrap().colors.background,0x2e3440);
        assert!(!presets.iter().find(|p|p.id=="catppuccin/latte").unwrap().dark);
        assert!(presets.iter().find(|p|p.id=="catppuccin/mocha").unwrap().dark);
    }
    #[test]
    fn adaptive_colors_keep_text_readable() {
        for rgb in [[255,0,0,255],[0,255,0,255],[0,0,255,255],[40,180,220,255],[180,100,210,255]] {
            let theme=artwork_theme(rgb.repeat(4096)).unwrap();
            for c in [theme.dark,theme.light] {
                for background in [c.background,c.surface,c.sidebar,c.selected] {
                    assert!(contrast(Hsla::hex(c.muted),Hsla::hex(background))>=4.5);
                    assert!(contrast(Hsla::hex(c.foreground),Hsla::hex(background))>=4.5);
                }
                assert!(contrast(Hsla::hex(c.accent),Hsla::hex(c.on_accent))>=4.5);
            }
        }
        assert!(artwork_theme([128,128,128,255].repeat(4096)).is_none());
        assert!(artwork_theme(vec![1;65540]).is_none());
    }
}
#[cfg(test)]
mod tests {
    use super::*;

    fn image(colours: &[([u8; 3], usize)]) -> Vec<u8> {
        colours
            .iter()
            .flat_map(|&([red, green, blue], count)| {
                std::iter::repeat_n([red, green, blue, 255], count).flatten()
            })
            .collect()
    }

    #[test]
    fn finds_the_dominant_hue() {
        let pixels = image(&[([204, 34, 34], 900), ([32, 32, 32], 100)]);
        let colour = sampled(&pixels).primary.expect("a red image is colourful");

        assert!(colour.h < 0.02 || colour.h > 0.98, "hue was {}", colour.h);
        assert!(colour.s > 0.5, "saturation was {}", colour.s);
    }

    #[test]
    fn averages_across_the_bin_boundary() {
        let pixels = image(&[([255, 0, 60], 500), ([255, 60, 0], 500)]);
        let colour = sampled(&pixels).primary.expect("a red image is colourful");

        assert!(colour.h < 0.02 || colour.h > 0.98, "hue was {}", colour.h);
    }

    #[test]
    fn ignores_greyscale_artwork() {
        let pixels = image(&[([18, 18, 18], 500), ([200, 200, 200], 500)]);

        assert!(sampled(&pixels).primary.is_none());
    }

    #[test]
    fn ignores_a_small_splash_of_colour() {
        let pixels = image(&[([120, 120, 120], 990), ([0, 180, 255], 10)]);

        assert!(sampled(&pixels).primary.is_none());
    }

    #[test]
    fn fragmented_hue_on_black_still_names_it() {
        let pixels = image(&[
            ([170, 110, 220], 200),
            ([140, 70, 200], 200),
            ([120, 20, 20], 100),
            ([8, 8, 8], 500),
        ]);
        let colour = sampled(&pixels)
            .primary
            .expect("smeared purple names purple");

        assert!(colour.h > 0.68 && colour.h < 0.9, "hue was {}", colour.h);
    }

    #[test]
    fn light_accent_wins_on_a_dark_cover() {
        let pixels = image(&[
            ([170, 110, 220], 350),
            ([120, 20, 20], 350),
            ([8, 8, 8], 300),
        ]);
        let colour = sampled(&pixels)
            .primary
            .expect("a dark cover names its light accent");

        assert!(colour.h > 0.7 && colour.h < 0.88, "hue was {}", colour.h);
    }

    #[test]
    fn names_a_runner_up() {
        let pixels = image(&[
            ([220, 40, 40], 600),
            ([40, 120, 220], 300),
            ([120, 120, 120], 100),
        ]);
        let palette = sampled(&pixels);

        assert!(palette.primary.is_some());
        let second = palette.secondary.expect("two families name two hues");
        let gap = (palette.primary.unwrap().h - second.h)
            .abs()
            .min(1. - (palette.primary.unwrap().h - second.h).abs());
        assert!(gap > 0.1, "hues were {gap}");
    }

    #[test]
    fn one_family_names_no_runner_up() {
        let pixels = image(&[([90, 30, 130], 800), ([10, 10, 12], 200)]);
        let palette = sampled(&pixels);

        assert!(palette.primary.is_some());
        assert!(palette.secondary.is_none());
    }
}
