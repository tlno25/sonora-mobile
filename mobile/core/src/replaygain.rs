//! Portable ReplayGain attenuation for native volume APIs (0–1).
//! Preserve positive headroom, never boost or clip. Unknown tags use unity.
use lofty::{file::TaggedFile, file::TaggedFileExt, tag::ItemKey};

fn decibels(value:&str)->Option<f64> {
    value.trim().trim_end_matches(|c:char|c.is_ascii_alphabetic()).trim()
        .parse::<f64>().ok().filter(|v|v.is_finite()&&(-60.0..=60.0).contains(v))
}
fn attenuation(gain:f64,peak:Option<f64>)->u32 {
    let factor=10_f64.powf(gain/20.0).min(1.0);
    let ceiling=peak.filter(|v|v.is_finite()&&*v>0.0).map(|v|1.0/v).unwrap_or(1.0);
    (factor.min(ceiling).clamp(0.0,1.0)*1000.0).floor() as u32
}
pub(crate) fn track_gain(tagged:&TaggedFile)->u32 {
    // Prefer track tags across all tag formats, then album fallback.
    for (gain,peak) in [(ItemKey::ReplayGainTrackGain,ItemKey::ReplayGainTrackPeak),
        (ItemKey::ReplayGainAlbumGain,ItemKey::ReplayGainAlbumPeak)] {
        for tag in tagged.tags() {
            if let Some(db)=tag.get_string(gain).and_then(decibels) {
                return attenuation(db,tag.get_string(peak).and_then(|v|v.trim().parse().ok()));
            }
        }
    }
    1000
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn gain_is_bounded_and_respects_peak() {
        assert_eq!(decibels(" -6.02 dB "),Some(-6.02));
        assert!(decibels("NaN").is_none());
        assert!(decibels("-9999 dB").is_none());
        assert!((499..=501).contains(&attenuation(-6.02,None)));
        assert_eq!(attenuation(6.0,None),1000);
        assert_eq!(attenuation(0.0,Some(2.0)),500);
        assert_eq!(attenuation(0.0,Some(f64::NAN)),1000);
    }
}
