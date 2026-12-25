use fensy_engine::{
    dispatch, dispatch_json,
    logger::{drain_logs, log_error, log_info, set_stderr_logging},
    protocol::{EngineRequest, EngineResponse},
    ENGINE_VERSION,
};
use std::env;
use std::fs;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{Shutdown, TcpListener, TcpStream};

const DEFAULT_DAEMON_PORT: u16 = 30610;

fn get_flag(args: &[String], flag: &str) -> Option<String> {
    let eq_prefix = format!("{flag}=");
    let mut iter = args.iter();
    while let Some(arg) = iter.next() {
        if arg == flag {
            return iter.next().cloned();
        }
        if let Some(val) = arg.strip_prefix(&eq_prefix) {
            return Some(val.to_owned());
        }
    }
    None
}

fn require_flag(args: &[String], flag: &str) -> Result<String, String> {
    get_flag(args, flag).ok_or_else(|| format!("Missing required flag {flag}"))
}

fn read_plugin_yaml(args: &[String]) -> Result<String, String> {
    let yaml_path = require_flag(args, "--plugin")?;
    fs::read_to_string(&yaml_path)
        .map_err(|e| format!("Failed to read plugin YAML '{yaml_path}': {e}"))
}

fn emit_and_exit(resp: EngineResponse) -> ! {
    let ok = resp.ok;
    let pretty = serde_json::to_string_pretty(&resp).unwrap_or_else(|e| {
        format!(
            "{{\n  \"ok\": false,\n  \"data\": null,\n  \"error\": \"Serialization error: {e}\",\n  \"logs\": []\n}}"
        )
    });
    println!("{pretty}");
    std::process::exit(if ok { 0 } else { 1 });
}

fn emit_raw_json_and_exit(raw_resp: &str) -> ! {
    match serde_json::from_str::<EngineResponse>(raw_resp) {
        Ok(resp) => emit_and_exit(resp),
        Err(e) => emit_and_exit(EngineResponse::failure(format!(
            "Invalid EngineResponse JSON: {e}"
        ))),
    }
}

fn write_http_json(stream: &mut TcpStream, status: &str, body: &str) -> io::Result<()> {
    let bytes = body.as_bytes();
    let header = format!(
        "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        bytes.len()
    );
    stream.write_all(header.as_bytes())?;
    stream.write_all(bytes)?;
    stream.flush()?;
    let _ = stream.shutdown(Shutdown::Write);
    Ok(())
}

fn handle_connection(mut stream: TcpStream, actual_port: u16) -> io::Result<bool> {
    let _ = stream.set_read_timeout(Some(std::time::Duration::from_secs(30)));
    let (method, path, body_str) = {
        let mut reader = BufReader::new(&mut stream);
        let mut request_line = String::new();
        if reader.read_line(&mut request_line)? == 0 {
            return Ok(false);
        }
        let mut parts = request_line.split_whitespace();
        let method = parts.next().unwrap_or("").to_uppercase();
        let raw_path = parts.next().unwrap_or("/");
        let path = raw_path.split('?').next().unwrap_or(raw_path).to_owned();

        let mut content_length: usize = 0;
        loop {
            let mut line = String::new();
            let n = reader.read_line(&mut line)?;
            if n == 0 || line == "\r\n" || line == "\n" {
                break;
            }
            if let Some((k, v)) = line.split_once(':') {
                if k.trim().eq_ignore_ascii_case("content-length") {
                    content_length = v.trim().parse::<usize>().unwrap_or(0);
                }
            }
        }

        let mut body = vec![0u8; content_length];
        if content_length > 0 {
            reader.read_exact(&mut body)?;
        }
        (method, path, String::from_utf8_lossy(&body).into_owned())
    };

    match (method.as_str(), path.as_str()) {
        ("GET", "/health") | ("GET", "/version") => {
            let payload = serde_json::json!({
                "status": "ok",
                "version": ENGINE_VERSION,
                "port": actual_port,
            })
            .to_string();
            write_http_json(&mut stream, "200 OK", &payload)?;
            Ok(false)
        }
        ("GET", "/logs") => {
            let logs = drain_logs();
            let payload = serde_json::to_string(&logs).unwrap_or_else(|_| "[]".to_owned());
            write_http_json(&mut stream, "200 OK", &payload)?;
            Ok(false)
        }
        ("POST", "/invoke") => {
            let payload = dispatch_json(&body_str);
            write_http_json(&mut stream, "200 OK", &payload)?;
            Ok(false)
        }
        ("POST", "/shutdown") => {
            write_http_json(&mut stream, "200 OK", r#"{"status":"shutting_down"}"#)?;
            Ok(true)
        }
        _ => {
            write_http_json(
                &mut stream,
                "404 Not Found",
                r#"{"ok":false,"error":"Not found"}"#,
            )?;
            Ok(false)
        }
    }
}

fn run_serve(args: &[String]) -> Result<(), String> {
    let port = match get_flag(args, "--port") {
        Some(p) => p
            .parse::<u16>()
            .map_err(|e| format!("Invalid --port '{p}': {e}"))?,
        None => DEFAULT_DAEMON_PORT,
    };

    let listener = TcpListener::bind(("127.0.0.1", port))
        .map_err(|e| format!("Failed to bind 127.0.0.1:{port}: {e}"))?;
    let actual_port = listener.local_addr().map(|a| a.port()).unwrap_or(port);

    if let Some(pid_file) = get_flag(args, "--pid-file") {
        fs::write(&pid_file, std::process::id().to_string())
            .map_err(|e| format!("Failed to write pid file '{pid_file}': {e}"))?;
    }

    log_info(format!(
        "fensy-cli dev daemon listening on http://127.0.0.1:{actual_port}"
    ));

    for incoming in listener.incoming() {
        match incoming {
            Ok(stream) => match handle_connection(stream, actual_port) {
                Ok(true) => break,
                Ok(false) => {}
                Err(e) => log_error(format!("HTTP connection error: {e}")),
            },
            Err(e) => log_error(format!("TCP accept error: {e}")),
        }
    }

    Ok(())
}

fn main() {
    set_stderr_logging(true);

    let args: Vec<String> = env::args().collect();
    if args.len() <= 1 {
        let mut buffer = String::new();
        if io::stdin().read_to_string(&mut buffer).is_ok() && !buffer.trim().is_empty() {
            let raw = dispatch_json(buffer.trim());
            emit_raw_json_and_exit(&raw);
        }
        emit_and_exit(dispatch(EngineRequest::Ping));
    }

    let subcmd = args[1].as_str();
    let rest = &args[2..];

    let result: Result<EngineResponse, String> = match subcmd {
        "ping" | "--version" | "-V" => Ok(dispatch(EngineRequest::Ping)),
        "invoke" => {
            let raw_json = match get_flag(rest, "--json").or_else(|| rest.first().cloned()) {
                Some(j) => j,
                None => emit_and_exit(EngineResponse::failure("Missing required flag --json")),
            };
            let raw_resp = dispatch_json(&raw_json);
            emit_raw_json_and_exit(&raw_resp);
        }
        "unpack" => (|| {
            let input_path = require_flag(rest, "--in")?;
            let output_path = require_flag(rest, "--out")?;
            Ok(dispatch(EngineRequest::UnpackDatabase {
                input_path,
                output_path,
            }))
        })(),
        "categories" => (|| {
            let yaml_content = read_plugin_yaml(rest)?;
            let proxy_url = get_flag(rest, "--proxy");
            Ok(dispatch(EngineRequest::PluginCategories {
                yaml_content,
                proxy_url,
            }))
        })(),
        "catalog" => (|| {
            let yaml_content = read_plugin_yaml(rest)?;
            let category_id = require_flag(rest, "--category")?;
            let page = match get_flag(rest, "--page") {
                Some(p) => p
                    .parse::<i32>()
                    .map_err(|e| format!("Invalid --page '{p}': {e}"))?,
                None => 1,
            };
            let proxy_url = get_flag(rest, "--proxy");
            Ok(dispatch(EngineRequest::PluginCatalog {
                yaml_content,
                category_id,
                page,
                proxy_url,
            }))
        })(),
        "search" => (|| {
            let yaml_content = read_plugin_yaml(rest)?;
            let query = require_flag(rest, "--query")?;
            let proxy_url = get_flag(rest, "--proxy");
            Ok(dispatch(EngineRequest::PluginSearch {
                yaml_content,
                query,
                proxy_url,
            }))
        })(),
        "resolve" => (|| {
            let yaml_content = read_plugin_yaml(rest)?;
            let media_id = require_flag(rest, "--id")?;
            let proxy_url = get_flag(rest, "--proxy");
            Ok(dispatch(EngineRequest::PluginResolve {
                yaml_content,
                media_id,
                proxy_url,
            }))
        })(),
        "embed" => (|| {
            let title = require_flag(rest, "--title")?;
            let synopsis = get_flag(rest, "--synopsis");
            let genres = get_flag(rest, "--genres");
            let category = get_flag(rest, "--category");
            Ok(dispatch(EngineRequest::ComputeEmbedding {
                title,
                synopsis,
                genres,
                category,
            }))
        })(),
        "serve" => match run_serve(rest) {
            Ok(()) => std::process::exit(0),
            Err(e) => {
                log_error(&e);
                emit_and_exit(EngineResponse::failure(e));
            }
        },
        raw if raw.trim_start().starts_with('{') => {
            let raw_resp = dispatch_json(raw);
            emit_raw_json_and_exit(&raw_resp);
        }
        other => Err(format!("Unknown subcommand '{other}'")),
    };

    match result {
        Ok(resp) => emit_and_exit(resp),
        Err(e) => {
            log_error(&e);
            emit_and_exit(EngineResponse::failure(e));
        }
    }
}
