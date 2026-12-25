use serde::{Deserialize, Serialize};
use serde_yaml::{Mapping, Value};
use std::collections::HashMap;

fn val_to_string(v: &Value) -> Option<String> {
    match v {
        Value::Null => None,
        Value::Bool(b) => Some(b.to_string()),
        Value::Number(n) => Some(n.to_string()),
        Value::String(s) => Some(s.clone()),
        other => serde_yaml::to_string(other)
            .ok()
            .map(|s| s.trim().to_string()),
    }
}

fn map_get<'a>(map: &'a Mapping, key: &str) -> Option<&'a Value> {
    map.get(Value::String(key.to_string()))
}

fn map_get_string(map: &Mapping, key: &str) -> Option<String> {
    map_get(map, key).and_then(val_to_string)
}

fn read_string_map(map: &Mapping, key: &str) -> HashMap<String, String> {
    let mut out = HashMap::new();
    if let Some(Value::Mapping(inner)) = map_get(map, key) {
        for (k, v) in inner {
            if let (Some(ks), Some(vs)) = (val_to_string(k), val_to_string(v)) {
                out.insert(ks, vs);
            }
        }
    }
    out
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PluginDatabaseConfig {
    pub enabled: bool,
    pub format: String,
    pub url: String,
    pub checksum_url: String,
    pub sync_interval_hours: u64,
    pub filename: String,
}

impl Default for PluginDatabaseConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            format: "sqlite-zstd".to_string(),
            url: String::new(),
            checksum_url: String::new(),
            sync_interval_hours: 6,
            filename: "catalog.db".to_string(),
        }
    }
}

impl PluginDatabaseConfig {
    pub fn from_yaml(yaml: Option<&Value>, default_filename: &str) -> Self {
        let Some(Value::Mapping(map)) = yaml else {
            return Self {
                filename: default_filename.to_string(),
                ..Self::default()
            };
        };

        let raw_filename = map_get_string(map, "filename")
            .map(|s| s.trim().to_string())
            .unwrap_or_default();
        let sync_interval_hours = map_get_string(map, "sync_interval_hours")
            .and_then(|s| s.parse::<u64>().ok())
            .unwrap_or(6);

        Self {
            enabled: matches!(map_get(map, "enabled"), Some(Value::Bool(true))),
            format: map_get_string(map, "format").unwrap_or_else(|| "sqlite-zstd".to_string()),
            url: map_get_string(map, "url").unwrap_or_default(),
            checksum_url: map_get_string(map, "checksum_url").unwrap_or_default(),
            sync_interval_hours,
            filename: if raw_filename.is_empty() {
                default_filename.to_string()
            } else {
                raw_filename
            },
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SourceManifest {
    pub id: String,
    pub name: String,
    pub version: String,
    #[serde(rename = "type")]
    pub r#type: String,
    pub base_url: String,
    pub fallback_url: Option<String>,
    pub headers: HashMap<String, String>,
    pub database: Option<PluginDatabaseConfig>,
}

impl SourceManifest {
    pub fn from_yaml_str(yaml_content: &str) -> Result<(SourceManifest, Value), String> {
        let doc: Value =
            serde_yaml::from_str(yaml_content).map_err(|e| format!("Invalid YAML: {e}"))?;
        let manifest = Self::from_yaml(&doc)?;
        Ok((manifest, doc))
    }

    pub fn from_yaml(yaml: &Value) -> Result<SourceManifest, String> {
        let Value::Mapping(map) = yaml else {
            return Err("Plugin YAML must be a key-value map.".to_string());
        };

        let headers = read_string_map(map, "headers");

        let raw_id = map_get_string(map, "id")
            .map(|s| s.trim().to_string())
            .unwrap_or_default();
        let id = if raw_id.is_empty() {
            "unknown".to_string()
        } else {
            raw_id
        };

        let default_db_filename = if id == "unknown" {
            "catalog.db".to_string()
        } else {
            format!("{id}.db")
        };

        let database = match map_get(map, "database") {
            Some(v @ Value::Mapping(_)) => {
                Some(PluginDatabaseConfig::from_yaml(Some(v), &default_db_filename))
            }
            _ => None,
        };

        Ok(Self {
            id,
            name: map_get_string(map, "name").unwrap_or_else(|| "Untitled Source".to_string()),
            version: map_get_string(map, "version").unwrap_or_else(|| "1.0.0".to_string()),
            r#type: map_get_string(map, "type").unwrap_or_else(|| "rest-json".to_string()),
            base_url: map_get_string(map, "base_url").unwrap_or_default(),
            fallback_url: map_get_string(map, "fallback_url"),
            headers,
            database,
        })
    }
}
