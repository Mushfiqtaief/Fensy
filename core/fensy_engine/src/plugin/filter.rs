pub const BLOCKED_CATEGORY_IDS: &[&str] = &["11", "12", "13", "14", "36"];

pub const SQL_GUARD: &str = "m.category_id NOT IN ('11','12','13','14','36') \
AND (m.sub_category_id IS NULL OR m.sub_category_id NOT IN ('11','12','13','14','36'))";

const CATEGORY_KEYWORDS: &[&str] = &[
    "software",
    "softwares",
    "pc software",
    "windows software",
    "game",
    "games",
    "pc game",
    "pc games",
    "console games",
    "linux games",
    "game mods",
    "application",
    "applications",
    "app",
    "apps",
    "apk",
    "android apps",
    "android games",
    "mobile apps",
    "iphone apps",
    "operating system",
    "operating systems",
    "windows os",
    "utility",
    "utilities",
    "tools",
    "toolkit",
    "driver",
    "drivers",
    "crack",
    "iso",
    "antivirus",
    "tutorial",
    "tutorials",
    "ebook",
    "ebooks",
    "audiobook",
    "audiobooks",
    "magazine",
    "magazines",
    "comic",
    "comics",
    "book",
    "books",
    "pdf",
    "pdf books",
    "firmware",
];

const TITLE_KEYWORDS: &[&str] = &[
    "apk",
    "apks",
    "pc software",
    "software",
    "portable",
    "repack",
    "repacks",
    "multiboot",
    "keymaker",
    "keygen",
    "crack",
    "cracked",
    "activator",
    "driver",
    "drivers",
    "setup",
    "installer",
    "toolkit",
    "pc game",
    "pc games",
    "android app",
    "android apps",
    "android game",
    "android games",
    "windows os",
    "windows 7",
    "windows 8",
    "windows 10",
    "windows 11",
    "macos",
    "pcmover",
    "pctrans",
    "after effects",
    "premiere pro",
    "photoshop",
    "illustrator",
    "modelsim",
    "matlab",
    "autocad",
    "easeus",
    "medi cat",
    "probook",
    "notebook pc",
    "iso",
];

pub const BLOCKED_EXTENSIONS: &[&str] = &[
    ".exe", ".zip", ".rar", ".7z", ".iso", ".apk", ".dmg", ".msi", ".pkg", ".bin", ".cue",
    ".torrent", ".pdf", ".epub", ".mobi", ".cbr", ".cbz", ".tar", ".gz",
];

pub fn is_blocked_category_id(id: Option<&str>) -> bool {
    MediaFilter::is_blocked_category_id(id)
}

pub fn is_non_video_category(name: &str) -> bool {
    MediaFilter::is_non_video_category(name)
}

pub fn is_non_video_media(title: &str, synopsis: Option<&str>) -> bool {
    MediaFilter::is_non_video_media(title, synopsis)
}

pub struct MediaFilter;

impl MediaFilter {
    pub fn is_blocked_category_id(id: Option<&str>) -> bool {
        let Some(raw) = id else {
            return false;
        };
        let trimmed = raw.trim();
        BLOCKED_CATEGORY_IDS.contains(&trimmed)
    }

    pub fn is_non_video_category(name: &str) -> bool {
        let lower = name.to_lowercase();
        let trimmed = lower.trim();
        if trimmed.is_empty() {
            return false;
        }
        matches_any_word(trimmed, CATEGORY_KEYWORDS)
    }

    pub fn is_non_video_media(title: &str, synopsis: Option<&str>) -> bool {
        let lower_title = title.to_lowercase();
        let lower_synopsis = synopsis.map(str::to_lowercase).unwrap_or_default();

        for ext in BLOCKED_EXTENSIONS {
            let ext_space = format!("{ext} ");
            let ext_bracket = format!("{ext}]");
            let ext_paren = format!("{ext})");
            if lower_title.ends_with(ext)
                || lower_title.contains(&ext_space)
                || lower_title.contains(&ext_bracket)
                || lower_title.contains(&ext_paren)
                || lower_synopsis.ends_with(ext)
                || lower_synopsis.contains(&ext_space)
            {
                return true;
            }
        }

        if matches_any_word(&lower_title, TITLE_KEYWORDS) {
            return true;
        }

        if lower_title.contains("(pc)") {
            return true;
        }

        false
    }
}

fn is_word_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'_'
}

fn contains_word_bounded(haystack: &str, keyword: &str) -> bool {
    let bytes = haystack.as_bytes();
    let kw_len = keyword.len();
    for (start, _) in haystack.match_indices(keyword) {
        let end = start + kw_len;
        let left_ok = start == 0 || !is_word_byte(bytes[start - 1]);
        let right_ok = end == bytes.len() || !is_word_byte(bytes[end]);
        if left_ok && right_ok {
            return true;
        }
    }
    false
}

fn matches_any_word(text: &str, keywords: &[&str]) -> bool {
    if text.is_empty() {
        return false;
    }
    keywords.iter().any(|kw| contains_word_bounded(text, kw))
}
