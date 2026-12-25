use fensy_engine::{
    logger::log_info,
    protocol::EngineResponse,
    ENGINE_VERSION,
};
use std::fs;
use std::io::{self, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

fn pick_free_port() -> u16 {
    let listener = TcpListener::bind(("127.0.0.1", 0)).expect("bind ephemeral port");
    listener.local_addr().expect("local addr").port()
}

fn send_http_request(
    port: u16,
    method: &str,
    path: &str,
    body: Option<&str>,
) -> io::Result<(u16, String)> {
    let mut stream = TcpStream::connect(("127.0.0.1", port))?;
    stream.set_read_timeout(Some(Duration::from_secs(5)))?;
    let payload = body.unwrap_or("");
    let req = format!(
        "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{payload}",
        payload.len()
    );
    stream.write_all(req.as_bytes())?;
    stream.flush()?;

    let mut raw_resp = String::new();
    stream.read_to_string(&mut raw_resp)?;

    let (header_part, body_part) = raw_resp
        .split_once("\r\n\r\n")
        .or_else(|| raw_resp.split_once("\n\n"))
        .unwrap_or((&raw_resp, ""));
    let status_line = header_part.lines().next().unwrap_or("");
    let status_code = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse::<u16>().ok())
        .unwrap_or(0);

    Ok((status_code, body_part.to_owned()))
}

#[test]
fn test_loopback_http_daemon_health_invoke_and_shutdown() {
    let bin = env!("CARGO_BIN_EXE_fensy-cli");
    let port = pick_free_port();
    let pid_file = std::env::temp_dir().join(format!(
        "fensy_cli_daemon_test_{}_{}.pid",
        std::process::id(),
        port
    ));
    let _ = fs::remove_file(&pid_file);

    let mut child = Command::new(bin)
        .args([
            "serve",
            "--port",
            &port.to_string(),
            "--pid-file",
            pid_file.to_str().expect("valid pid path"),
        ])
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .expect("failed to spawn fensy-cli serve");

    let start = Instant::now();
    let mut health_body = String::new();
    let mut health_status = 0u16;
    while start.elapsed() < Duration::from_secs(5) {
        if let Ok((status, body)) = send_http_request(port, "GET", "/health", None) {
            health_status = status;
            health_body = body;
            break;
        }
        thread::sleep(Duration::from_millis(25));
    }

    assert_eq!(health_status, 200, "GET /health should return HTTP 200");
    let health_json: serde_json::Value =
        serde_json::from_str(&health_body).expect("valid health JSON");
    assert_eq!(health_json.get("status").and_then(|v| v.as_str()), Some("ok"));
    assert_eq!(
        health_json.get("version").and_then(|v| v.as_str()),
        Some(ENGINE_VERSION)
    );
    assert_eq!(
        health_json.get("port").and_then(|v| v.as_u64()),
        Some(u64::from(port))
    );
    assert!(pid_file.exists(), "pid-file should be written by serve");

    // POST /invoke with {"op":"ping"}
    let (ping_status, ping_body) =
        send_http_request(port, "POST", "/invoke", Some(r#"{"op":"ping"}"#))
            .expect("POST /invoke ping");
    assert_eq!(ping_status, 200);
    let ping_resp: EngineResponse =
        serde_json::from_str(&ping_body).expect("valid EngineResponse for ping");
    assert!(ping_resp.ok);
    assert!(ping_resp.error.is_none());
    let ping_data = ping_resp.data.expect("ping data present");
    assert_eq!(ping_data.get("pong").and_then(|v| v.as_bool()), Some(true));
    assert_eq!(
        ping_data.get("version").and_then(|v| v.as_str()),
        Some(ENGINE_VERSION)
    );
    assert!(
        !ping_resp.logs.is_empty(),
        "Expected logs in ping EngineResponse"
    );
    assert!(ping_resp
        .logs
        .iter()
        .any(|l| l.message.contains("Ping received")));

    // POST /invoke with {"op":"compute_embedding","title":"Dune"}
    let (emb_status, emb_body) = send_http_request(
        port,
        "POST",
        "/invoke",
        Some(r#"{"op":"compute_embedding","title":"Dune"}"#),
    )
    .expect("POST /invoke compute_embedding");
    assert_eq!(emb_status, 200);
    let emb_resp: EngineResponse =
        serde_json::from_str(&emb_body).expect("valid EngineResponse for compute_embedding");
    assert!(emb_resp.ok);
    assert!(emb_resp.error.is_none());
    let emb_b64 = emb_resp
        .data
        .as_ref()
        .and_then(|d| d.get("embedding_b64"))
        .and_then(|v| v.as_str())
        .expect("embedding_b64 string present");
    assert!(!emb_b64.is_empty());

    // GET /logs
    let (logs_status, logs_body) =
        send_http_request(port, "GET", "/logs", None).expect("GET /logs");
    assert_eq!(logs_status, 200);
    let logs_arr: serde_json::Value =
        serde_json::from_str(&logs_body).expect("valid logs JSON array");
    assert!(logs_arr.is_array());

    // POST /shutdown
    let (shut_status, shut_body) =
        send_http_request(port, "POST", "/shutdown", None).expect("POST /shutdown");
    assert_eq!(shut_status, 200);
    let shut_json: serde_json::Value =
        serde_json::from_str(&shut_body).expect("valid shutdown JSON");
    assert_eq!(
        shut_json.get("status").and_then(|v| v.as_str()),
        Some("shutting_down")
    );

    let status = child.wait().expect("wait for fensy-cli shutdown");
    assert!(status.success(), "fensy-cli serve should exit with code 0");
    let _ = fs::remove_file(&pid_file);
}

#[test]
fn test_cli_subcommands_ping_embed_and_invoke() {
    let bin = env!("CARGO_BIN_EXE_fensy-cli");

    let ping_out = Command::new(bin)
        .arg("ping")
        .output()
        .expect("run fensy-cli ping");
    assert!(ping_out.status.success());
    let ping_resp: EngineResponse =
        serde_json::from_slice(&ping_out.stdout).expect("parse ping stdout");
    assert!(ping_resp.ok);
    assert!(!ping_resp.logs.is_empty());

    let embed_out = Command::new(bin)
        .args([
            "embed",
            "--title",
            "Dune",
            "--synopsis",
            "Desert planet Arrakis",
            "--genres",
            "Sci-Fi",
        ])
        .output()
        .expect("run fensy-cli embed");
    assert!(embed_out.status.success());
    let embed_resp: EngineResponse =
        serde_json::from_slice(&embed_out.stdout).expect("parse embed stdout");
    assert!(embed_resp.ok);
    let b64 = embed_resp
        .data
        .as_ref()
        .and_then(|d| d.get("embedding_b64"))
        .and_then(|v| v.as_str())
        .unwrap_or("");
    assert!(!b64.is_empty());

    let invoke_out = Command::new(bin)
        .args(["invoke", "--json", r#"{"op":"ping"}"#])
        .output()
        .expect("run fensy-cli invoke");
    assert!(invoke_out.status.success());
    let invoke_resp: EngineResponse =
        serde_json::from_slice(&invoke_out.stdout).expect("parse invoke stdout");
    assert!(invoke_resp.ok);

    // Log helper sanity check in process
    log_info("in-process log check");
}
