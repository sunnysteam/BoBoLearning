use crate::cloud::CloudMediaKind;

/// 现有 Web 和 Android 客户端会再次按 fileName 倒序排列。
/// 只为列表生成与手机相机同格式的名称，网盘目录和收藏仍使用原名。
pub(crate) fn display_name(kind: CloudMediaKind, original: &str) -> String {
    camera_name(kind, original).unwrap_or_else(|| original.to_owned())
}

fn camera_name(kind: CloudMediaKind, original: &str) -> Option<String> {
    let (stem, extension) = original.rsplit_once('.')?;
    if extension.is_empty() {
        return None;
    }
    let (prefix, rest) = stem.split_at(stem.find(|c: char| c.is_ascii_digit())?);
    let camera_prefix = match kind {
        CloudMediaKind::Video => "VID",
        CloudMediaKind::Photo => "IMG",
    };
    let prefix = prefix.strip_suffix('_').unwrap_or(prefix);
    let wechat = prefix.eq_ignore_ascii_case("mmexport")
        || prefix.eq_ignore_ascii_case("wx_camera")
        || match kind {
            CloudMediaKind::Video => prefix.eq_ignore_ascii_case("video") || prefix == "微信视频",
            CloudMediaKind::Photo => prefix == "微信图片",
        };
    if !wechat && !prefix.is_empty() && !prefix.eq_ignore_ascii_case(camera_prefix) {
        return None;
    }

    let (digits, suffix) = leading_digits(rest);
    let (time, suffix) = match digits.len() {
        13 if wechat => (beijing_time(digits.parse().ok()?)?, suffix),
        14 => (calendar_time(&digits[..8], &digits[8..])?, suffix),
        8 => {
            let (clock, suffix) = leading_digits(suffix.strip_prefix(['_', '-'])?);
            (calendar_time(digits, clock)?, suffix)
        }
        _ => return None,
    };
    if !suffix.is_empty() && !suffix.starts_with(['_', '-', '.', ' ', '(']) {
        return None;
    }
    Some(format!("{camera_prefix}_{time}{suffix}.{extension}"))
}

fn leading_digits(value: &str) -> (&str, &str) {
    value.split_at(value.bytes().take_while(u8::is_ascii_digit).count())
}

/// 文件名中的日历时间已经是本地时间，不能再次加八小时。
fn calendar_time(date: &str, clock: &str) -> Option<String> {
    if clock.len() != 6 {
        return None;
    }
    let year = date[..4].parse().ok()?;
    let month = date[4..6].parse().ok()?;
    let day = date[6..].parse().ok()?;
    if !(2000..=2099).contains(&year)
        || !(1..=days_in_month(year, month)?).contains(&day)
        || &clock[..2] > "23"
        || &clock[2..4] > "59"
        || &clock[4..] > "59"
    {
        return None;
    }
    Some(format!("{date}_{clock}"))
}

/// 仅在 2000 至 2099 年范围内处理相机日期，期间每四年一闰。
fn days_in_month(year: u32, month: u32) -> Option<u32> {
    match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => Some(31),
        4 | 6 | 9 | 11 => Some(30),
        2 => Some(if year.is_multiple_of(4) { 29 } else { 28 }),
        _ => None,
    }
}

/// 微信毫秒时间戳按固定 UTC+8 换算，不受容器时区影响。
fn beijing_time(millis: u64) -> Option<String> {
    const UNIX_SECONDS_AT_2000: u64 = 946_684_800;
    let seconds = (millis / 1000 + 8 * 3600).checked_sub(UNIX_SECONDS_AT_2000)?;
    let mut days = u32::try_from(seconds / 86_400).ok()?;
    for year in 2000_u32..=2099 {
        let year_days = if year.is_multiple_of(4) { 366 } else { 365 };
        if days >= year_days {
            days -= year_days;
            continue;
        }
        for month in 1..=12 {
            let month_days = days_in_month(year, month)?;
            if days < month_days {
                return Some(format!(
                    "{year}{month:02}{:02}_{:02}{:02}{:02}_{:03}",
                    days + 1,
                    seconds / 3600 % 24,
                    seconds / 60 % 60,
                    seconds % 60,
                    millis % 1000
                ));
            }
            days -= month_days;
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::{CloudMediaKind::*, display_name};

    #[test]
    fn 毫秒时间戳按北京时间跨年和闰日且不丢毫秒() {
        for (original, expected) in [
            ("mmexport1709222399999.JPG", "IMG_20240229_235959_999.JPG"),
            ("mmexport_1709222400000.jpg", "IMG_20240301_000000_000.jpg"),
            ("wx_camera_1767196799999.jpg", "IMG_20251231_235959_999.jpg"),
            (
                "WX_CAMERA_1767196800000(1).jpg",
                "IMG_20260101_000000_000(1).jpg",
            ),
        ] {
            assert_eq!(display_name(Photo, original), expected);
        }
    }

    #[test]
    fn 微信日历时间与相机文件名使用同一格式且保留序号() {
        for (original, expected) in [
            ("微信视频_20240229070503_2.MP4", "VID_20240229_070503_2.MP4"),
            ("微信视频20261219_164417.mp4", "VID_20261219_164417.mp4"),
            ("VID20261219164417.mp4", "VID_20261219_164417.mp4"),
            ("20261219_164417.mp4", "VID_20261219_164417.mp4"),
            ("VID_20261219_164417_822.mp4", "VID_20261219_164417_822.mp4"),
        ] {
            assert_eq!(display_name(Video, original), expected);
        }
        assert_eq!(
            display_name(Photo, "微信图片_20261219170929.jpg"),
            "IMG_20261219_170929.jpg"
        );
    }

    #[test]
    fn 无法可靠判断时间的文件不改名() {
        for original in [
            "周末郊游.jpg",
            "假期_20261219170929.jpg",
            "1797669857822.jpg",
            "微信图片_20260229000000.jpg",
            "微信图片_20261301000000.jpg",
            "微信图片_20260100235959.jpg",
            "微信图片_20260101240000.jpg",
            "微信图片_20260101006000.jpg",
            "微信图片_20260101000060.jpg",
            "微信图片_20261219_文字.jpg",
            "微信图片_202612191709290.jpg",
            "mmexport9999999999999.jpg",
            "wx_camera_123456.jpg",
            "mmexport1797669857822",
            "IMG_0001.jpg",
        ] {
            assert_eq!(display_name(Photo, original), original);
        }
        assert_eq!(display_name(Video, "video_123.mp4"), "video_123.mp4");
    }
}
