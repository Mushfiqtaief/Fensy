use fensy_engine::plugin::bdix::BdixRewriter;
use fensy_engine::plugin::filter::{
    is_blocked_category_id, is_non_video_category, is_non_video_media,
};
use fensy_engine::plugin::jsonpath::{evaluate_template, extract, value_to_string};
use fensy_engine::plugin::manifest::SourceManifest;
use serde_json::json;
use std::collections::HashMap;

#[test]
fn test_jsonpath_and_bdix_rewriter() {
    let mock_json = json!({
        "pagination": {"active": 1, "pages": 100, "total": 2000},
        "posts": [
            {
                "id": 101,
                "title": "Test Movie",
                "type": "singleVideo",
                "imageSm": "poster1.jpg"
            },
            {
                "id": 102,
                "title": "Test Series",
                "type": "series",
                "imageSm": "poster2.jpg"
            }
        ],
        "content": "http://index2.circleftp.net/FILE/Movie.mkv"
    });

    assert_eq!(extract(&mock_json, "$"), mock_json);
    assert_eq!(extract(&mock_json, "$.pagination.pages"), json!(100));
    assert_eq!(extract(&mock_json, "$.posts.0.title"), json!("Test Movie"));
    assert_eq!(extract(&mock_json, "$.posts[0].title"), json!("Test Movie"));
    assert_eq!(
        extract(&mock_json, "$.content"),
        json!("http://index2.circleftp.net/FILE/Movie.mkv")
    );

    assert_eq!(value_to_string(&json!(null)), None);
    assert_eq!(value_to_string(&json!("abc")), Some("abc".to_string()));
    assert_eq!(value_to_string(&json!(101)), Some("101".to_string()));
    assert_eq!(value_to_string(&json!(true)), Some("true".to_string()));

    let item = &mock_json["posts"][0];
    let vars = HashMap::from([(
        "base_url".to_string(),
        "http://new.circleftp.net:5000".to_string(),
    )]);
    assert_eq!(
        evaluate_template("{base_url}/uploads/{$.imageSm}", item, &vars),
        "http://new.circleftp.net:5000/uploads/poster1.jpg"
    );

    // Wildcard tests
    let nested = json!({
        "data": {
            "results": [
                {"subjects": [{"title": "A"}, {"title": "B"}]},
                {"subjects": [{"title": "C"}]}
            ]
        }
    });
    assert_eq!(
        extract(&nested, "$.data.results[*].subjects[*].title"),
        json!(["A", "B", "C"])
    );

    let sibling_arrays = json!({
        "items": [
            {"tags": ["x"]},
            {"tags": ["y", "z"]}
        ]
    });
    assert_eq!(
        extract(&sibling_arrays, "$.items[*].tags"),
        json!(["x", "y", "z"])
    );
    assert_eq!(extract(&json!([1, 2, 3]), "$[*]"), json!([1, 2, 3]));
    assert_eq!(extract(&json!({"a": 1}), "$.missing[*]"), json!([]));
    assert_eq!(extract(&json!({"a": []}), "$.a[*].b"), json!([]));
    assert_eq!(extract(&json!({"a": [null]}), "$.a[*].b"), json!([]));
    assert_eq!(extract(&json!({"a": {"b": 42}}), "$.a[*].b"), json!([42]));

    let mixed = json!({
        "items": [
            {"covers": [{"url": "u1"}]},
            {"covers": [{"url": "u2"}]}
        ]
    });
    assert_eq!(
        extract(&mixed, "$.items[*].covers[0].url"),
        json!(["u1", "u2"])
    );

    // BDIX Rewriter tests
    let rewrite_map = HashMap::from([
        ("index2.circleftp.net".to_string(), "15.1.4.5".to_string()),
        ("ftp7.circleftp.net".to_string(), "15.1.4.8".to_string()),
    ]);
    assert_eq!(
        BdixRewriter::rewrite_url(
            "http://index2.circleftp.net/FILE/English%20Movies/test.mkv",
            &rewrite_map
        ),
        "http://15.1.4.5/FILE/English%20Movies/test.mkv"
    );
    assert_eq!(
        BdixRewriter::rewrite_url(
            "http://index2.circleftp.net:8080/a.mp4",
            &rewrite_map
        ),
        "http://15.1.4.5:8080/a.mp4"
    );

    let port_map = HashMap::from([(
        "index2.circleftp.net".to_string(),
        "15.1.4.5:9000".to_string(),
    )]);
    assert_eq!(
        BdixRewriter::rewrite_url(
            "http://index2.circleftp.net:8080/media/index2.circleftp.net_sample.mp4?source=index2.circleftp.net",
            &port_map
        ),
        "http://15.1.4.5:9000/media/index2.circleftp.net_sample.mp4?source=index2.circleftp.net"
    );
    assert_eq!(
        BdixRewriter::rewrite_url("http://index2.circleftp.net/a.mp4", &port_map),
        "http://15.1.4.5:9000/a.mp4"
    );

    let ipv6_map = HashMap::from([(
        "source.media.local".to_string(),
        "2001:db8::1".to_string(),
    )]);
    assert_eq!(
        BdixRewriter::rewrite_url("http://source.media.local/stream.m3u8", &ipv6_map),
        "http://[2001:db8::1]/stream.m3u8"
    );
}

#[test]
fn test_manifest_config_parsing() {
    let legacy_yaml = r#"
id: legacy.source
name: Legacy Source
version: 2.1.0
type: rest-json
base_url: https://legacy.example.com
headers:
  X-Token: abc123
"#;
    let (legacy, _) = SourceManifest::from_yaml_str(legacy_yaml).expect("valid legacy yaml");
    assert_eq!(legacy.id, "legacy.source");
    assert_eq!(legacy.name, "Legacy Source");
    assert_eq!(legacy.version, "2.1.0");
    assert_eq!(legacy.r#type, "rest-json");
    assert_eq!(legacy.base_url, "https://legacy.example.com");
    assert_eq!(legacy.headers.get("X-Token").map(String::as_str), Some("abc123"));
    assert!(legacy.database.is_none());

    // Default database.filename = <id>.db
    let db_yaml = r#"
id: global.source
name: Global Source
base_url: https://source.example.com
database:
  enabled: true
  url: https://example.com/db.zst
  checksum_url: https://example.com/db.sha256
"#;
    let (with_db, _) = SourceManifest::from_yaml_str(db_yaml).expect("valid db yaml");
    let p_db = with_db.database.expect("database present");
    assert!(p_db.enabled);
    assert_eq!(p_db.filename, "global.source.db");
    assert_eq!(p_db.sync_interval_hours, 6);
}

#[test]
fn test_media_and_category_filter() {
    assert!(is_blocked_category_id(Some("11")));
    assert!(is_blocked_category_id(Some("12")));
    assert!(is_blocked_category_id(Some("13")));
    assert!(is_blocked_category_id(Some("14")));
    assert!(is_blocked_category_id(Some("36")));
    assert!(!is_blocked_category_id(Some("1")));
    assert!(!is_blocked_category_id(None));

    assert!(is_non_video_category("PC Software"));
    assert!(is_non_video_category("Software"));
    assert!(is_non_video_category("PC Games"));
    assert!(is_non_video_category("Windows Applications"));
    assert!(is_non_video_category("Operating Systems"));
    assert!(is_non_video_category("Utilities & Drivers"));
    assert!(is_non_video_category("Comic & Magazine Books"));
    assert!(is_non_video_category("Android Apps (APK)"));
    assert!(is_non_video_category("E-Books & Tutorials"));
    assert!(is_non_video_category("Mobile Apps & Games"));

    assert!(!is_non_video_category("English Movies (1080p)"));
    assert!(!is_non_video_category("TV Series (Hindi)"));
    assert!(!is_non_video_category("Anime Series"));
    assert!(!is_non_video_category("Featured Movies"));
    assert!(!is_non_video_category("Happiness"));
    assert!(!is_non_video_category("Apples of Discord"));

    assert!(is_non_video_media("Adobe Photoshop 2024 v25.exe", None));
    assert!(is_non_video_media("Grand Theft Auto V.zip", None));
    assert!(is_non_video_media("Windows 11 23H2 Pro.iso", None));
    assert!(is_non_video_media("Setup Crack.rar", None));
    assert!(is_non_video_media("Grand Theft Auto.apk", None));
    assert!(is_non_video_media("Python Cookbook 3rd Edition.pdf", None));
    assert!(is_non_video_media("Batman comic issue 1.cbr", None));
    assert!(is_non_video_media("Circle Network Apk", None));
    assert!(is_non_video_media("Smart Switch PC Setup Samsung", None));
    assert!(is_non_video_media("PCmover Enterprise 11.1.1011.56", None));
    assert!(is_non_video_media("adobe after effects cs4 (PC)", None));
    assert!(is_non_video_media("ModelSim (PC)", None));
    assert!(is_non_video_media("EaseUS Todo PCTrans Professional", None));
    assert!(is_non_video_media(
        "MediCat USB - A Multiboot Linux Toolkit",
        None
    ));
    assert!(is_non_video_media(
        "HP ProBook 645 G4 Notebook PC Audio Driver",
        None
    ));

    assert!(!is_non_video_media("Dune: Part Two (2024) [1080p]", None));
    assert!(!is_non_video_media("Shogun S01E05 720p WEB-DL", None));
    assert!(!is_non_video_media(
        "Bulbuli - Coke Studio Bangla.mp4",
        None
    ));
}
