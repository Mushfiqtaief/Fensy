use crate::logger::{log_info, log_warn};
use crate::plugin::bdix;
use crate::plugin::filter;
use crate::plugin::jsonpath;
use crate::plugin::manifest::SourceManifest;
use serde::{Deserialize, Serialize};
use serde_json::Value as JsonValue;
use serde_yaml::{Mapping as YamlMapping, Value as YamlValue};
use std::collections::HashMap;
use std::time::Duration;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CategoryItem {
    pub id: String,
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub parent_id: Option<String>,
    #[serde(default)]
    pub children: Vec<CategoryItem>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MediaItemDto {
    pub id: String,
    pub title: String,
    #[serde(rename = "type")]
    pub media_type: String,
    pub poster_url: Option<String>,
    pub year: Option<String>,
    pub quality: Option<String>,
    pub duration: Option<String>,
    pub synopsis: Option<String>,
    pub plugin_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PlayableEpisodeDto {
    pub title: String,
    pub link: String,
    pub season_num: Option<i32>,
    pub episode_num: Option<i32>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PlayableSeasonDto {
    pub season_name: String,
    #[serde(default)]
    pub episodes: Vec<PlayableEpisodeDto>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PlayableSourceDto {
    pub title: String,
    pub is_movie: bool,
    pub direct_url: Option<String>,
    #[serde(default)]
    pub seasons: Vec<PlayableSeasonDto>,
    #[serde(default)]
    pub headers: HashMap<String, String>,
}

pub fn parse_media_type(
    raw: Option<&str>,
    title: Option<&str>,
    synopsis: Option<&str>,
) -> &'static str {
    let Some(r) = raw else {
        return "other";
    };
    let lower = r.trim().to_lowercase();
    if lower.contains("singlevideo") || lower.contains("movie") {
        return if title.is_some_and(|t| filter::is_non_video_media(t, synopsis)) {
            "other"
        } else {
            "movie"
        };
    }
    if lower.contains("series") || lower.contains("tv") {
        return if title.is_some_and(|t| filter::is_non_video_media(t, synopsis)) {
            "other"
        } else {
            "series"
        };
    }
    if lower.contains("live") || lower.contains("iptv") {
        return if title.is_some_and(|t| filter::is_non_video_media(t, synopsis)) {
            "other"
        } else {
            "live"
        };
    }
    "other"
}

pub struct YamlPluginEngine {
    pub yaml: YamlValue,
    pub manifest: SourceManifest,
    pub ip_rewrite_map: HashMap<String, String>,
    direct_agent: ureq::Agent,
    proxied_agent: Option<ureq::Agent>,
}

impl YamlPluginEngine {
    pub fn new(yaml_content: &str, proxy_url: Option<&str>) -> Result<Self, String> {
        Self::from_yaml_str(yaml_content, proxy_url)
    }

    pub fn from_yaml_string(yaml_content: &str) -> Result<Self, String> {
        Self::from_yaml_str(yaml_content, None)
    }

    pub fn from_yaml_str(yaml_content: &str, proxy_url: Option<&str>) -> Result<Self, String> {
        let (manifest, yaml) = SourceManifest::from_yaml_str(yaml_content)?;
        let mut ip_rewrite_map = HashMap::new();
        if let Some(YamlValue::Mapping(rewrite_map)) = yaml_get(&yaml, "ip_rewrite") {
            for (k, v) in rewrite_map {
                if let (Some(ks), Some(vs)) = (yaml_val_to_string(k), yaml_val_to_string(v)) {
                    ip_rewrite_map.insert(ks, vs);
                }
            }
        }

        let direct_agent = ureq::AgentBuilder::new()
            .timeout_connect(Duration::from_secs(12))
            .timeout_read(Duration::from_secs(15))
            .timeout_write(Duration::from_secs(15))
            .build();

        let proxied_agent = match proxy_url.map(str::trim).filter(|s| !s.is_empty()) {
            Some(p) if !is_loopback_proxy_bypass(p, &manifest) => match ureq::Proxy::new(p) {
                Ok(proxy) => Some(
                    ureq::AgentBuilder::new()
                        .timeout_connect(Duration::from_secs(12))
                        .timeout_read(Duration::from_secs(15))
                        .timeout_write(Duration::from_secs(15))
                        .proxy(proxy)
                        .build(),
                ),
                Err(e) => {
                    log_warn(format!(
                        "Invalid proxy URL '{p}': {e}; using direct connection"
                    ));
                    None
                }
            },
            _ => None,
        };

        Ok(Self {
            yaml,
            manifest,
            ip_rewrite_map,
            direct_agent,
            proxied_agent,
        })
    }

    fn host_list(&self) -> Vec<String> {
        let mut out = vec![self.manifest.base_url.clone()];
        if let Some(fb) = &self.manifest.fallback_url {
            if !fb.is_empty() {
                out.push(fb.clone());
            }
        }
        out
    }

    fn agent_for_host(&self, host: &str) -> &ureq::Agent {
        if is_loopback_url(host) {
            &self.direct_agent
        } else {
            self.proxied_agent.as_ref().unwrap_or(&self.direct_agent)
        }
    }

    fn get_with_fallback(
        &self,
        endpoint: &str,
        query_params: &[(String, String)],
    ) -> Result<JsonValue, String> {
        let hosts = self.host_list();
        if hosts.is_empty() {
            return Err("No hosts configured in plugin manifest".to_string());
        }

        let path_with_query = build_path_with_query(endpoint, query_params);
        let mut last_error = String::new();

        for (i, host) in hosts.iter().enumerate() {
            let url = format!("{host}{path_with_query}");
            let agent = self.agent_for_host(host);
            let mut req = agent.get(&url);
            for (k, v) in &self.manifest.headers {
                req = req.set(k, v);
            }

            match req.call() {
                Ok(resp) => {
                    let text = resp
                        .into_string()
                        .map_err(|e| format!("Failed reading response from {url}: {e}"))?;
                    if text.trim().is_empty() {
                        return Ok(JsonValue::Null);
                    }
                    let json: JsonValue = serde_json::from_str(&text)
                        .map_err(|e| format!("Invalid JSON from {url}: {e}"))?;
                    return Ok(json);
                }
                Err(ureq::Error::Status(status, _)) => {
                    last_error = format!("HTTP {status} for {url}");
                    if i == hosts.len() - 1 {
                        return Err(last_error);
                    }
                    log_warn(format!(
                        "Primary URL {host} failed for {endpoint} ({status}). Retrying with fallback."
                    ));
                }
                Err(ureq::Error::Transport(transport_err)) => {
                    last_error = format!("Transport error for {url}: {transport_err}");
                    if i == hosts.len() - 1 {
                        return Err(last_error);
                    }
                    log_warn(format!(
                        "Primary URL {host} failed for {endpoint} ({transport_err}). Retrying with fallback."
                    ));
                }
            }
        }

        Err(last_error)
    }

    pub fn get_categories(&mut self) -> Result<Vec<CategoryItem>, String> {
        let Some(YamlValue::Mapping(section)) = yaml_get(&self.yaml, "categories").cloned() else {
            return Ok(Vec::new());
        };

        let endpoint =
            map_get_str(&section, "endpoint").unwrap_or_else(|| "/api/categories".to_string());
        let selector = map_get_str(&section, "selector").unwrap_or_else(|| "$".to_string());
        let mapping = map_get_mapping(&section, "mapping");

        let mut query_params = Vec::new();
        if let Some(raw_params) = map_get_mapping(&section, "params") {
            for (k, v) in raw_params {
                if let (Some(ks), Some(vs)) = (yaml_val_to_string(k), yaml_val_to_string(v)) {
                    query_params.push((ks, vs));
                }
            }
        }

        log_info(format!(
            "Fetching categories from {} ({})",
            endpoint, self.manifest.id
        ));
        let data = self.get_with_fallback(&endpoint, &query_params)?;
        let raw_list = jsonpath::extract(&data, &selector);
        let Some(arr) = raw_list.as_array() else {
            return Ok(Vec::new());
        };

        let id_path = mapping
            .and_then(|m| map_get_str(m, "id"))
            .unwrap_or_else(|| "$.id".to_string());
        let name_path = mapping
            .and_then(|m| map_get_str(m, "name"))
            .unwrap_or_else(|| "$.name".to_string());
        let children_path = mapping
            .and_then(|m| map_get_str(m, "children"))
            .unwrap_or_else(|| "$.subCategory".to_string());

        let mut categories = Vec::new();
        for raw in arr {
            if !raw.is_object() {
                continue;
            }
            let id =
                jsonpath::value_to_string(&jsonpath::extract(raw, &id_path)).unwrap_or_default();
            let name =
                jsonpath::value_to_string(&jsonpath::extract(raw, &name_path)).unwrap_or_default();

            if filter::is_non_video_category(&name) {
                continue;
            }

            let mut children = Vec::new();
            let raw_children = jsonpath::extract(raw, &children_path);
            if let Some(child_arr) = raw_children.as_array() {
                for c in child_arr {
                    if !c.is_object() {
                        continue;
                    }
                    let cid = jsonpath::value_to_string(&jsonpath::extract(c, &id_path))
                        .unwrap_or_default();
                    let cname = jsonpath::value_to_string(&jsonpath::extract(c, &name_path))
                        .unwrap_or_default();
                    if !cid.is_empty() && !cname.is_empty() && !filter::is_non_video_category(&cname)
                    {
                        children.push(CategoryItem {
                            id: cid,
                            name: cname,
                            parent_id: Some(id.clone()),
                            children: Vec::new(),
                        });
                    }
                }
            }

            if !id.is_empty() && !name.is_empty() {
                categories.push(CategoryItem {
                    id,
                    name,
                    parent_id: None,
                    children,
                });
            }
        }

        Ok(categories)
    }

    pub fn get_catalog(&mut self, category_id: &str, page: i32) -> Result<Vec<MediaItemDto>, String> {
        let Some(YamlValue::Mapping(section)) = yaml_get(&self.yaml, "catalog").cloned() else {
            return Ok(Vec::new());
        };

        let endpoint =
            map_get_str(&section, "endpoint").unwrap_or_else(|| "/api/posts".to_string());
        let selector = map_get_str(&section, "selector").unwrap_or_else(|| "$.posts".to_string());
        let mapping = map_get_mapping(&section, "mapping").cloned();

        let page_str = page.to_string();
        let mut query_params = Vec::new();
        if let Some(raw_params) = map_get_mapping(&section, "params") {
            for (k, v) in raw_params {
                if let (Some(ks), Some(vs)) = (yaml_val_to_string(k), yaml_val_to_string(v)) {
                    let val = vs
                        .replace("{category_id}", category_id)
                        .replace("{page}", &page_str);
                    query_params.push((ks, val));
                }
            }
        }

        log_info(format!(
            "Fetching catalog category={category_id} page={page} ({})",
            self.manifest.id
        ));
        let data = self.get_with_fallback(&endpoint, &query_params)?;
        let raw_list = jsonpath::extract(&data, &selector);
        let Some(arr) = raw_list.as_array() else {
            return Ok(Vec::new());
        };

        Ok(self.parse_media_list(arr, mapping.as_ref()))
    }

    pub fn search(&mut self, query: &str) -> Result<Vec<MediaItemDto>, String> {
        let Some(YamlValue::Mapping(section)) = yaml_get(&self.yaml, "search").cloned() else {
            return Ok(Vec::new());
        };

        let endpoint =
            map_get_str(&section, "endpoint").unwrap_or_else(|| "/api/posts".to_string());
        let selector = map_get_str(&section, "selector").unwrap_or_else(|| "$.posts".to_string());
        let mapping = map_get_mapping(&section, "mapping").cloned();

        let mut query_params = Vec::new();
        if let Some(raw_params) = map_get_mapping(&section, "params") {
            for (k, v) in raw_params {
                if let (Some(ks), Some(vs)) = (yaml_val_to_string(k), yaml_val_to_string(v)) {
                    query_params.push((ks, vs.replace("{query}", query)));
                }
            }
        }

        log_info(format!(
            "Searching query='{query}' via {} ({})",
            endpoint, self.manifest.id
        ));
        let data = self.get_with_fallback(&endpoint, &query_params)?;
        let raw_list = jsonpath::extract(&data, &selector);
        let Some(arr) = raw_list.as_array() else {
            return Ok(Vec::new());
        };

        Ok(self.parse_media_list(arr, mapping.as_ref()))
    }

    fn parse_media_list(
        &self,
        raw_list: &[JsonValue],
        mapping: Option<&YamlMapping>,
    ) -> Vec<MediaItemDto> {
        let id_path = clean_path(
            &mapping
                .and_then(|m| map_get_str(m, "id"))
                .unwrap_or_else(|| "$.id".to_string()),
        )
        .to_string();
        let title_path = clean_path(
            &mapping
                .and_then(|m| map_get_str(m, "title"))
                .unwrap_or_else(|| "$.title".to_string()),
        )
        .to_string();
        let type_path = clean_path(
            &mapping
                .and_then(|m| map_get_str(m, "type"))
                .unwrap_or_else(|| "$.type".to_string()),
        )
        .to_string();
        let poster_tpl = mapping
            .and_then(|m| map_get_str(m, "poster"))
            .unwrap_or_default();
        let year_path = clean_path(
            &mapping
                .and_then(|m| map_get_str(m, "year"))
                .unwrap_or_else(|| "$.year".to_string()),
        )
        .to_string();
        let quality_path = clean_path(
            &mapping
                .and_then(|m| map_get_str(m, "quality"))
                .unwrap_or_else(|| "$.quality".to_string()),
        )
        .to_string();
        let duration_path = clean_path(
            &mapping
                .and_then(|m| map_get_str(m, "duration"))
                .unwrap_or_else(|| "$.watchTime".to_string()),
        )
        .to_string();
        let synopsis_path = clean_path(
            &mapping
                .and_then(|m| map_get_str(m, "synopsis"))
                .unwrap_or_else(|| "$.metaData".to_string()),
        )
        .to_string();

        let mut tpl_vars = HashMap::new();
        tpl_vars.insert("base_url".to_string(), self.manifest.base_url.clone());
        tpl_vars.insert(
            "fallback_url".to_string(),
            self.manifest
                .fallback_url
                .clone()
                .unwrap_or_else(|| self.manifest.base_url.clone()),
        );

        let mut items = Vec::new();
        for raw in raw_list {
            if !raw.is_object() {
                continue;
            }
            let id =
                jsonpath::value_to_string(&jsonpath::extract(raw, &id_path)).unwrap_or_default();
            let title =
                jsonpath::value_to_string(&jsonpath::extract(raw, &title_path)).unwrap_or_default();
            let raw_type = jsonpath::value_to_string(&jsonpath::extract(raw, &type_path));
            let year = jsonpath::value_to_string(&jsonpath::extract(raw, &year_path));
            let quality = jsonpath::value_to_string(&jsonpath::extract(raw, &quality_path));
            let duration = jsonpath::value_to_string(&jsonpath::extract(raw, &duration_path));
            let synopsis = jsonpath::value_to_string(&jsonpath::extract(raw, &synopsis_path));

            let poster_url = if !poster_tpl.is_empty() {
                Some(jsonpath::evaluate_template(&poster_tpl, raw, &tpl_vars))
            } else {
                None
            };

            if !id.is_empty()
                && !title.is_empty()
                && !filter::is_non_video_media(&title, synopsis.as_deref())
                && !has_non_video_category(raw)
            {
                let media_type =
                    parse_media_type(raw_type.as_deref(), Some(&title), synopsis.as_deref())
                        .to_string();
                items.push(MediaItemDto {
                    id,
                    title,
                    media_type,
                    poster_url,
                    year,
                    quality,
                    duration,
                    synopsis,
                    plugin_id: self.manifest.id.clone(),
                });
            }
        }
        items
    }

    pub fn resolve(&mut self, media_id: &str) -> Result<PlayableSourceDto, String> {
        let Some(YamlValue::Mapping(section)) = yaml_get(&self.yaml, "resolve").cloned() else {
            return Err("Missing resolve section in plugin YAML.".to_string());
        };

        let raw_endpoint =
            map_get_str(&section, "endpoint").unwrap_or_else(|| "/api/posts/{id}".to_string());
        let endpoint = raw_endpoint.replace("{id}", &encode_uri_component(media_id));

        log_info(format!(
            "Resolving media_id='{media_id}' via {endpoint} ({})",
            self.manifest.id
        ));
        let data = self.get_with_fallback(&endpoint, &[])?;

        let movie_section = map_get_mapping(&section, "movie");
        let series_section = map_get_mapping(&section, "series");

        let title = jsonpath::value_to_string(&jsonpath::extract(&data, "$.title"))
            .unwrap_or_else(|| "Media".to_string());
        let raw_type = jsonpath::value_to_string(&jsonpath::extract(&data, "$.type"));
        let media_type = parse_media_type(raw_type.as_deref(), Some(&title), None);

        if media_type == "series" {
            if let Some(series_sec) = series_section {
                let seasons_path = map_get_str(series_sec, "seasons")
                    .unwrap_or_else(|| "$.content".to_string());
                let season_name_key = map_get_str(series_sec, "season_name")
                    .unwrap_or_else(|| "$.seasonName".to_string());
                let episodes_key = map_get_str(series_sec, "episodes")
                    .unwrap_or_else(|| "$.episodes".to_string());
                let ep_title_key = map_get_str(series_sec, "episode_title")
                    .unwrap_or_else(|| "$.title".to_string());
                let ep_link_key = map_get_str(series_sec, "episode_link")
                    .unwrap_or_else(|| "$.link".to_string());

                let raw_seasons = jsonpath::extract(&data, &seasons_path);
                let mut seasons = Vec::new();

                if let Some(seasons_arr) = raw_seasons.as_array() {
                    let mut s_num = 0i32;
                    for raw_s in seasons_arr {
                        if !raw_s.is_object() {
                            continue;
                        }
                        s_num += 1;
                        let s_name = jsonpath::value_to_string(&jsonpath::extract(
                            raw_s,
                            &season_name_key,
                        ))
                        .unwrap_or_else(|| format!("Season {s_num}"));
                        let raw_eps = jsonpath::extract(raw_s, &episodes_key);
                        let mut episodes = Vec::new();

                        if let Some(eps_arr) = raw_eps.as_array() {
                            let mut ep_num = 0i32;
                            for raw_ep in eps_arr {
                                if !raw_ep.is_object() {
                                    continue;
                                }
                                ep_num += 1;
                                let ep_title = jsonpath::value_to_string(&jsonpath::extract(
                                    raw_ep,
                                    &ep_title_key,
                                ))
                                .unwrap_or_else(|| format!("Episode {ep_num}"));
                                let mut ep_link = jsonpath::value_to_string(&jsonpath::extract(
                                    raw_ep,
                                    &ep_link_key,
                                ))
                                .unwrap_or_default();
                                if !ep_link.is_empty() {
                                    ep_link = bdix::rewrite_url(&ep_link, &self.ip_rewrite_map);
                                    episodes.push(PlayableEpisodeDto {
                                        title: ep_title,
                                        link: ep_link,
                                        season_num: Some(s_num),
                                        episode_num: Some(ep_num),
                                    });
                                }
                            }
                        }

                        seasons.push(PlayableSeasonDto {
                            season_name: s_name,
                            episodes,
                        });
                    }
                }

                return Ok(PlayableSourceDto {
                    title,
                    is_movie: false,
                    direct_url: None,
                    seasons,
                    headers: self.manifest.headers.clone(),
                });
            }
        }

        let link_path = movie_section
            .and_then(|m| map_get_str(m, "link"))
            .unwrap_or_else(|| "$.content".to_string());
        let mut direct_url =
            jsonpath::value_to_string(&jsonpath::extract(&data, &link_path)).unwrap_or_default();
        if !direct_url.is_empty() {
            direct_url = bdix::rewrite_url(&direct_url, &self.ip_rewrite_map);
        }

        Ok(PlayableSourceDto {
            title,
            is_movie: true,
            direct_url: Some(direct_url),
            seasons: Vec::new(),
            headers: self.manifest.headers.clone(),
        })
    }
}

fn is_loopback_url(url_str: &str) -> bool {
    if let Ok(parsed) = url::Url::parse(url_str) {
        if let Some(h) = parsed.host_str() {
            return matches!(
                h.to_lowercase().as_str(),
                "127.0.0.1" | "localhost" | "::1" | "[::1]" | "0.0.0.0"
            );
        }
    }
    let lower = url_str.to_lowercase();
    lower.contains("://127.0.0.1")
        || lower.contains("://localhost")
        || lower.contains("://[::1]")
        || lower.contains("://0.0.0.0")
}

fn is_loopback_proxy_bypass(proxy_url: &str, manifest: &SourceManifest) -> bool {
    let trimmed = proxy_url.trim().to_lowercase();
    if trimmed == "127.0.0.1" || trimmed == "localhost" {
        return true;
    }
    !manifest.base_url.is_empty() && is_loopback_url(&manifest.base_url)
}

fn encode_uri_component(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for b in input.bytes() {
        match b {
            b'A'..=b'Z'
            | b'a'..=b'z'
            | b'0'..=b'9'
            | b'-'
            | b'_'
            | b'.'
            | b'!'
            | b'~'
            | b'*'
            | b'\''
            | b'('
            | b')' => out.push(b as char),
            _ => {
                use std::fmt::Write as _;
                let _ = write!(&mut out, "%{b:02X}");
            }
        }
    }
    out
}

fn build_path_with_query(endpoint: &str, query_params: &[(String, String)]) -> String {
    if query_params.is_empty() {
        return endpoint.to_string();
    }
    let query: Vec<String> = query_params
        .iter()
        .map(|(k, v)| format!("{}={}", encode_uri_component(k), encode_uri_component(v)))
        .collect();
    let sep = if endpoint.contains('?') { '&' } else { '?' };
    format!("{endpoint}{sep}{}", query.join("&"))
}

fn clean_path(path: &str) -> &str {
    let trimmed = path.trim();
    if trimmed.starts_with('{') && trimmed.ends_with('}') && trimmed.len() >= 2 {
        trimmed[1..trimmed.len() - 1].trim()
    } else {
        trimmed
    }
}

fn has_non_video_category(raw: &JsonValue) -> bool {
    let raw_cats = jsonpath::extract(raw, "$.categories");
    let Some(arr) = raw_cats.as_array() else {
        return false;
    };
    for cat in arr {
        if let Some(name) = cat.get("name").and_then(jsonpath::value_to_string) {
            if filter::is_non_video_category(&name) {
                return true;
            }
        }
    }
    false
}

fn yaml_val_to_string(v: &YamlValue) -> Option<String> {
    match v {
        YamlValue::Null => None,
        YamlValue::Bool(b) => Some(b.to_string()),
        YamlValue::Number(n) => Some(n.to_string()),
        YamlValue::String(s) => Some(s.clone()),
        other => serde_yaml::to_string(other)
            .ok()
            .map(|s| s.trim().to_string()),
    }
}

fn yaml_get<'a>(val: &'a YamlValue, key: &str) -> Option<&'a YamlValue> {
    let YamlValue::Mapping(map) = val else {
        return None;
    };
    map_get(map, key)
}

fn map_get<'a>(map: &'a YamlMapping, key: &str) -> Option<&'a YamlValue> {
    map.get(YamlValue::String(key.to_string()))
}

fn map_get_str(map: &YamlMapping, key: &str) -> Option<String> {
    map_get(map, key).and_then(yaml_val_to_string)
}

fn map_get_mapping<'a>(map: &'a YamlMapping, key: &str) -> Option<&'a YamlMapping> {
    match map_get(map, key) {
        Some(YamlValue::Mapping(m)) => Some(m),
        _ => None,
    }
}
