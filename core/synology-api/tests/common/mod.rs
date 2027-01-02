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

/// The SynoToken of every call in the recycle bin tests. DSM refuses a call
/// that comes without it (error 119), so their mocks all ask for the header.
pub const TOKEN: &str = "TOK";

/// One page of the listing that reads the recycle bin. The check that comes
/// before a permanent delete uses it too.
pub fn bin_page(folder: &str, offset: usize) -> Matcher {
    exactly(&[
        ("api", "SYNO.FileStation.List"),
        ("version", "2"),
        ("method", "list"),
        ("folder_path", folder),
        ("additional", r#"["size","time","real_path"]"#),
        ("offset", &offset.to_string()),
        ("limit", "1000"),
        ("_sid", "SID"),
    ])
}

/// One page of the listing that only looks for a name: in the destination
/// before a restore, and in the bin to see whether a file is gone.
pub fn name_page(folder: &str, offset: usize) -> Matcher {
    exactly(&[
        ("api", "SYNO.FileStation.List"),
        ("version", "2"),
        ("method", "list"),
        ("folder_path", folder),
        ("offset", &offset.to_string()),
        ("limit", "1000"),
        ("_sid", "SID"),
    ])
}

/// The move that restores `file` of the recycle folder `from` into `to`. A
/// move and not a copy, and never over another file.
pub fn restore_of(file: &str, from: &str, to: &str) -> Matcher {
    exactly(&[
        ("api", "SYNO.FileStation.CopyMove"),
        ("version", "3"),
        ("method", "start"),
        ("path", &format!(r#"["{from}/{file}"]"#)),
        ("dest_folder_path", to),
        ("overwrite", "false"),
        ("remove_src", "true"),
        ("_sid", "SID"),
    ])
}

/// The permanent delete of exactly the one file `path`.
pub fn delete_of(path: &str) -> Matcher {
    exactly(&[
        ("api", "SYNO.FileStation.Delete"),
        ("version", "2"),
        ("method", "start"),
        ("path", &format!(r#"["{path}"]"#)),
        ("_sid", "SID"),
    ])
}

/// The small thumbnail of a file in the recycle bin.
pub fn bin_thumbnail(path: &str) -> Matcher {
    exactly(&[
        ("api", "SYNO.FileStation.Thumb"),
        ("version", "2"),
        ("method", "get"),
        ("path", path),
        ("size", "small"),
        ("_sid", "SID"),
    ])
}

/// The question whether the recycle bin of the user homes is on.
pub fn user_home() -> Matcher {
    exactly(&[
        ("api", "SYNO.Core.User.Home"),
        ("version", "1"),
        ("method", "get"),
        ("_sid", "SID"),
    ])
}
