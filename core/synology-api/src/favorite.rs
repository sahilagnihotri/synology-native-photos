//! `SYNO.Foto.Browse.Item` `method=set_favorite`: put photos into the user's
//! Favorites, or take them out.
//!
//! Known since version 7 only. Request shape as the NAS's own web page sends
//! it, with `favorite=true` measured against the real NAS on 2026-12-31:
//! `id=[ids]` as a JSON array and `favorite=true` or `false`. The flag lives
//! in the Photos database. The photo's file is not touched, unlike
//! `method=set` with a rating or a description, which writes into the file and
//! is not used here.

use crate::album_write::json_int_array;
use crate::envelope::decode_write_success;
use crate::namespace::browse_item_api;
use crate::transport::Transport;
use models::{CoreError, Space};

/// The first version of `Browse.Item` that knows `set_favorite`.
pub const SET_FAVORITE_VERSION: u32 = 7;

/// Marks `item_ids` as favorites, or no longer. Fails closed on
/// `success:false`.
pub async fn set_favorite(
    transport: &Transport,
    sid: &str,
    space: Space,
    item_ids: &[i64],
    favorite: bool,
    version: u32,
    syno_token: Option<&str>,
) -> Result<(), CoreError> {
    let version_str = version.to_string();
    let ids = json_int_array(item_ids);
    let form: Vec<(&str, &str)> = vec![
        ("api", browse_item_api(space)),
        ("version", &version_str),
        ("method", "set_favorite"),
        ("id", &ids),
        ("favorite", if favorite { "true" } else { "false" }),
        ("_sid", sid),
    ];
    let body = transport.post_form_text(&form, syno_token).await?;
    decode_write_success(&body)
}
