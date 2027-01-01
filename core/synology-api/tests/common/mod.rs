//! What the mock tests share about the requests they expect.
#![allow(dead_code)] // every test file uses its own part of it

use mockito::Matcher;

/// The blocks a list of photos asks for. Without `thumbnail` the NAS leaves out
/// `cache_key` and `unit_id`, and no photo can be shown.
pub const ITEM_ADDITIONAL: &str =
    r#"["thumbnail","resolution","exif","description","rating","video_meta","gps"]"#;

/// A query of exactly these parameters: a missing one does not match, and
/// neither does an extra one.
pub fn exactly(params: &[(&str, &str)]) -> Matcher {
    let mut all: Vec<Matcher> = params
        .iter()
        .map(|(name, value)| Matcher::UrlEncoded((*name).into(), (*value).into()))
        .collect();
    let others = params.len() - 1;
    all.push(Matcher::Regex(format!("^[^&]+(&[^&]+){{{others}}}$")));
    Matcher::AllOf(all)
}

/// `exactly` for one page of a list, asked for with the session `SID`.
pub fn page(
    (api, version, method): (&str, &str, &str),
    (offset, limit): (&str, &str),
    additional: &str,
    filters: &[(&str, &str)],
) -> Matcher {
    let mut params = vec![
        ("api", api),
        ("version", version),
        ("method", method),
        ("offset", offset),
        ("limit", limit),
        ("additional", additional),
        ("_sid", "SID"),
    ];
    params.extend_from_slice(filters);
    exactly(&params)
}
