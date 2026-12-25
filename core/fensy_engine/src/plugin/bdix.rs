use std::collections::HashMap;

pub fn rewrite_url(url: &str, rewrite_map: &HashMap<String, String>) -> String {
    BdixRewriter::rewrite_url(url, rewrite_map)
}

pub struct BdixRewriter;

impl BdixRewriter {
    pub fn rewrite_url(url: &str, rewrite_map: &HashMap<String, String>) -> String {
        if url.trim().is_empty() || rewrite_map.is_empty() {
            return url.to_string();
        }

        if let Some(rewritten) = try_rewrite_parsed(url, rewrite_map) {
            return rewritten;
        }

        let mut result = url.to_string();
        for (host_key, target) in rewrite_map {
            let pat_slash = format!("://{host_key}/");
            let pat_colon = format!("://{host_key}:");
            if result.contains(&pat_slash) || result.contains(&pat_colon) {
                result = result.replace(&pat_slash, &format!("://{target}/"));
                result = result.replace(&pat_colon, &format!("://{target}:"));
            }
        }
        result
    }
}

fn try_rewrite_parsed(url: &str, rewrite_map: &HashMap<String, String>) -> Option<String> {
    let scheme_sep = url.find("://")?;
    let after_scheme_idx = scheme_sep + 3;
    let after_scheme = &url[after_scheme_idx..];

    let auth_end = after_scheme
        .find(|c| matches!(c, '/' | '?' | '#'))
        .unwrap_or(after_scheme.len());
    let authority = &after_scheme[..auth_end];
    let rest = &after_scheme[auth_end..];

    let (userinfo_prefix, host_port) = match authority.rfind('@') {
        Some(at_idx) => (&authority[..=at_idx], &authority[at_idx + 1..]),
        None => ("", authority),
    };

    let (src_host_unbracketed, src_port) = parse_host_port(host_port)?;

    let target_raw = rewrite_map
        .get(src_host_unbracketed)
        .or_else(|| rewrite_map.get(&format!("[{src_host_unbracketed}]")))?;
    let target = target_raw.trim();
    if target.is_empty() {
        return None;
    }

    let is_raw_ipv6 =
        target.contains(':') && !target.contains('[') && target.find(':') != target.rfind(':');
    let target_normalized = if is_raw_ipv6 {
        format!("[{target}]")
    } else {
        target.to_string()
    };

    let (target_host_unbracketed, target_port) = parse_host_port(&target_normalized)?;
    let target_host_formatted = if target_host_unbracketed.contains(':') {
        format!("[{target_host_unbracketed}]")
    } else {
        target_host_unbracketed.to_string()
    };

    let final_port = target_port.or(src_port);
    let prefix = &url[..after_scheme_idx];

    match final_port {
        Some(port) => Some(format!(
            "{prefix}{userinfo_prefix}{target_host_formatted}:{port}{rest}"
        )),
        None => Some(format!(
            "{prefix}{userinfo_prefix}{target_host_formatted}{rest}"
        )),
    }
}

fn parse_host_port(host_port: &str) -> Option<(&str, Option<u16>)> {
    if host_port.is_empty() {
        return None;
    }
    if let Some(after_open) = host_port.strip_prefix('[') {
        let close_idx = after_open.find(']')?;
        let host = &after_open[..close_idx];
        let remainder = &after_open[close_idx + 1..];
        if remainder.is_empty() {
            return Some((host, None));
        }
        let port_str = remainder.strip_prefix(':')?;
        let port = port_str.parse::<u16>().ok()?;
        Some((host, Some(port)))
    } else if let Some((host, port_str)) = host_port.rsplit_once(':') {
        if host.is_empty() || host.contains(':') {
            return None;
        }
        let port = port_str.parse::<u16>().ok()?;
        Some((host, Some(port)))
    } else {
        Some((host_port, None))
    }
}
