use fensy_engine::plugin::engine::YamlPluginEngine;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};

#[allow(dead_code)]
#[derive(Debug, Clone)]
struct RecordedHit {
    method: String,
    path: String,
    query: String,
    body: Option<String>,
    headers: HashMap<String, String>,
}

struct MockServer {
    addr: std::net::SocketAddr,
    hits: Arc<Mutex<Vec<RecordedHit>>>,
    stop: Arc<AtomicBool>,
    handle: Option<JoinHandle<()>>,
}

impl MockServer {
    fn start<F>(handler: F) -> Self
    where
        F: Fn(&RecordedHit) -> (u16, Value) + Send + Sync + 'static,
    {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind loopback");
        let addr = listener.local_addr().expect("local_addr");
        let hits = Arc::new(Mutex::new(Vec::new()));
        let stop = Arc::new(AtomicBool::new(false));

        let hits_clone = Arc::clone(&hits);
        let stop_clone = Arc::clone(&stop);
        let handler = Arc::new(handler);

        let handle = thread::spawn(move || {
            for stream_res in listener.incoming() {
                if stop_clone.load(Ordering::Relaxed) {
                    break;
                }
                let Ok(mut stream) = stream_res else {
                    continue;
                };
                if stop_clone.load(Ordering::Relaxed) {
                    break;
                }
                let hits_inner = Arc::clone(&hits_clone);
                let handler_inner = Arc::clone(&handler);
                thread::spawn(move || {
                    if let Some(hit) = read_http_request(&mut stream) {
                        let (status, resp_json) = handler_inner(&hit);
                        if let Ok(mut guard) = hits_inner.lock() {
                            guard.push(hit);
                        }
                        write_http_response(&mut stream, status, &resp_json);
                    }
                });
            }
        });

        Self {
            addr,
            hits,
            stop,
            handle: Some(handle),
        }
    }

    fn base_url(&self) -> String {
        format!("http://127.0.0.1:{}", self.addr.port())
    }

    fn recorded_hits(&self) -> Vec<RecordedHit> {
        self.hits.lock().expect("hits lock").clone()
    }
}

impl Drop for MockServer {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        let _ = TcpStream::connect(self.addr);
        if let Some(h) = self.handle.take() {
            let _ = h.join();
        }
    }
}

fn read_http_request(stream: &mut TcpStream) -> Option<RecordedHit> {
    let mut reader = BufReader::new(stream.try_clone().ok()?);
    let mut request_line = String::new();
    if reader.read_line(&mut request_line).ok()? == 0 {
        return None;
    }
    let parts: Vec<&str> = request_line.trim().split_whitespace().collect();
    if parts.len() < 2 {
        return None;
    }
    let method = parts[0].to_uppercase();
    let target = parts[1];
    let (path, query) = match target.find('?') {
        Some(idx) => (target[..idx].to_string(), target[idx + 1..].to_string()),
        None => (target.to_string(), String::new()),
    };

    let mut headers = HashMap::new();
    let mut content_length = 0usize;
    loop {
        let mut line = String::new();
        let n = reader.read_line(&mut line).ok()?;
        if n == 0 || line == "\r\n" || line == "\n" {
            break;
        }
        if let Some((k, v)) = line.split_once(':') {
            let key = k.trim().to_lowercase();
            let val = v.trim().to_string();
            if key == "content-length" {
                content_length = val.parse::<usize>().unwrap_or(0);
            }
            headers.insert(key, val);
        }
    }

    let body = if content_length > 0 {
        let mut buf = vec![0u8; content_length];
        reader.read_exact(&mut buf).ok()?;
        Some(String::from_utf8_lossy(&buf).into_owned())
    } else {
        None
    };

    Some(RecordedHit {
        method,
        path,
        query,
        body,
        headers,
    })
}

fn write_http_response(stream: &mut TcpStream, status: u16, body_json: &Value) {
    let body_bytes = serde_json::to_vec(body_json).unwrap_or_default();
    let reason = match status {
        200 => "OK",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        429 => "Too Many Requests",
        500 => "Internal Server Error",
        _ => "Status",
    };
    let header = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body_bytes.len()
    );
    let _ = stream.write_all(header.as_bytes());
    let _ = stream.write_all(&body_bytes);
    let _ = stream.flush();
}

#[test]
fn test_circleftp_categories_catalog_search_and_resolve_with_ip_rewrite() {
    let server = MockServer::start(|hit| match hit.path.as_str() {
        "/api/categories" => (
            200,
            json!([
                {
                    "id": 1,
                    "name": "English Movies",
                    "subCategory": [
                        {"id": 10, "name": "1080p Movies"},
                        {"id": 11, "name": "PC Software"}
                    ]
                },
                {
                    "id": 12,
                    "name": "PC Games",
                    "subCategory": []
                },
                {
                    "id": 2,
                    "name": "TV Series",
                    "subCategory": []
                }
            ]),
        ),
        "/api/posts" => {
            if hit.query.contains("searchTerm=") {
                (
                    200,
                    json!({
                        "posts": [
                            {
                                "id": 501,
                                "title": "Dune: Part Two (2024)",
                                "type": "singleVideo",
                                "imageSm": "dune2.jpg",
                                "quality": "4K"
                            }
                        ]
                    }),
                )
            } else {
                (
                    200,
                    json!({
                        "pagination": {"active": 1, "pages": 5},
                        "posts": [
                            {
                                "id": 101,
                                "title": "Oppenheimer (2023)",
                                "type": "singleVideo",
                                "imageSm": "oppenheimer.jpg",
                                "year": "2023",
                                "quality": "1080p",
                                "watchTime": "3h 00m",
                                "metaData": "Biographical drama"
                            },
                            {
                                "id": 102,
                                "title": "Adobe Photoshop 2024 v25.exe",
                                "type": "singleVideo",
                                "imageSm": "ps.jpg"
                            },
                            {
                                "id": 103,
                                "title": "Hidden Tool",
                                "type": "singleVideo",
                                "imageSm": "tool.jpg",
                                "categories": [{"name": "Windows Software"}]
                            }
                        ]
                    }),
                )
            }
        }
        "/api/posts/101" => (
            200,
            json!({
                "id": 101,
                "title": "Oppenheimer (2023)",
                "type": "singleVideo",
                "content": "http://index2.circleftp.net/FILE/Movies/Oppenheimer.mkv"
            }),
        ),
        "/api/posts/202" => (
            200,
            json!({
                "id": 202,
                "title": "Shogun",
                "type": "series",
                "content": [
                    {
                        "seasonName": "Season 1",
                        "episodes": [
                            {
                                "title": "Anjin",
                                "link": "http://ftp7.circleftp.net/Series/Shogun/S01E01.mkv"
                            },
                            {
                                "title": "Servants of Two Masters",
                                "link": "http://ftp7.circleftp.net/Series/Shogun/S01E02.mkv"
                            }
                        ]
                    }
                ]
            }),
        ),
        _ => (404, json!({"error": "not found"})),
    });

    let yaml = format!(
        r#"
id: bdix.circleftp
name: Circle FTP
version: 2.0.0
type: rest-json
base_url: {base}
headers:
  User-Agent: FensyTest/1.0
categories:
  endpoint: /api/categories
  params:
    platform: web
  selector: $
  mapping:
    id: $.id
    name: $.name
    children: $.subCategory
catalog:
  endpoint: /api/posts
  params:
    categoryExact: "{{category_id}}"
    page: "{{page}}"
    limit: 20
    order: desc
  selector: $.posts
  mapping:
    id: $.id
    title: $.title
    type: $.type
    poster: "{{base_url}}/uploads/{{$.imageSm}}"
    year: $.year
    quality: $.quality
    duration: $.watchTime
    synopsis: $.metaData
search:
  endpoint: /api/posts
  params:
    searchTerm: "{{query}}"
    order: desc
  selector: $.posts
  mapping:
    id: $.id
    title: $.title
    type: $.type
    poster: "{{base_url}}/uploads/{{$.imageSm}}"
    quality: $.quality
resolve:
  endpoint: /api/posts/{{id}}
  movie:
    link: $.content
  series:
    seasons: $.content
    season_name: $.seasonName
    episodes: $.episodes
    episode_title: $.title
    episode_link: $.link
ip_rewrite:
  index2.circleftp.net: 15.1.4.5
  ftp7.circleftp.net: 15.1.4.8
"#,
        base = server.base_url()
    );

    let mut engine = YamlPluginEngine::from_yaml_str(&yaml, None).expect("parse CircleFTP yaml");

    // 1. Categories (with params + non-video filtering)
    let cats = engine.get_categories().expect("get_categories");
    assert_eq!(cats.len(), 2, "PC Games category must be filtered out");
    assert_eq!(cats[0].id, "1");
    assert_eq!(cats[0].name, "English Movies");
    assert_eq!(
        cats[0].children.len(),
        1,
        "PC Software subcategory must be filtered out"
    );
    assert_eq!(cats[0].children[0].id, "10");
    assert_eq!(cats[0].children[0].parent_id.as_deref(), Some("1"));
    assert_eq!(cats[1].id, "2");
    assert_eq!(cats[1].name, "TV Series");

    // 2. Catalog (with template poster and non-video item filtering)
    let catalog = engine.get_catalog("1", 2).expect("get_catalog");
    assert_eq!(catalog.len(), 1, "Non-video items must be filtered out");
    assert_eq!(catalog[0].id, "101");
    assert_eq!(catalog[0].title, "Oppenheimer (2023)");
    assert_eq!(catalog[0].media_type, "movie");
    assert_eq!(
        catalog[0].poster_url.as_deref(),
        Some(format!("{}/uploads/oppenheimer.jpg", server.base_url()).as_str())
    );
    assert_eq!(catalog[0].year.as_deref(), Some("2023"));
    assert_eq!(catalog[0].quality.as_deref(), Some("1080p"));
    assert_eq!(catalog[0].duration.as_deref(), Some("3h 00m"));
    assert_eq!(catalog[0].synopsis.as_deref(), Some("Biographical drama"));
    assert_eq!(catalog[0].plugin_id, "bdix.circleftp");

    // 3. Search
    let search_res = engine.search("dune").expect("search");
    assert_eq!(search_res.len(), 1);
    assert_eq!(search_res[0].id, "501");
    assert_eq!(search_res[0].title, "Dune: Part Two (2024)");
    assert_eq!(search_res[0].quality.as_deref(), Some("4K"));

    // 4. Movie resolve + BDIX ip_rewrite
    let movie = engine.resolve("101").expect("resolve movie");
    assert!(movie.is_movie);
    assert_eq!(movie.title, "Oppenheimer (2023)");
    assert_eq!(
        movie.direct_url.as_deref(),
        Some("http://15.1.4.5/FILE/Movies/Oppenheimer.mkv")
    );
    assert_eq!(
        movie.headers.get("User-Agent").map(String::as_str),
        Some("FensyTest/1.0")
    );

    // 5. Series resolve + BDIX ip_rewrite
    let series = engine.resolve("202").expect("resolve series");
    assert!(!series.is_movie);
    assert_eq!(series.title, "Shogun");
    assert_eq!(series.seasons.len(), 1);
    assert_eq!(series.seasons[0].season_name, "Season 1");
    assert_eq!(series.seasons[0].episodes.len(), 2);
    assert_eq!(series.seasons[0].episodes[0].title, "Anjin");
    assert_eq!(
        series.seasons[0].episodes[0].link,
        "http://15.1.4.8/Series/Shogun/S01E01.mkv"
    );
    assert_eq!(series.seasons[0].episodes[0].season_num, Some(1));
    assert_eq!(series.seasons[0].episodes[0].episode_num, Some(1));

    let hits = server.recorded_hits();
    assert!(hits
        .iter()
        .any(|h| h.path == "/api/categories" && h.query.contains("platform=web")));
    assert!(hits.iter().any(|h| h.path == "/api/posts"
        && h.query.contains("categoryExact=1")
        && h.query.contains("page=2")));
    assert!(hits
        .iter()
        .any(|h| h.path == "/api/posts" && h.query.contains("searchTerm=dune")));
}

