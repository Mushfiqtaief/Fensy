use crate::logger::{drain_logs, LogEntry};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;

const fn default_feed_count() -> usize {
    40
}

const fn default_diversity_lambda() -> f64 {
    0.65
}

const fn default_related_count() -> usize {
    15
}

const fn default_page() -> i32 {
    1
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EmbeddingInput {
    #[serde(default)]
    pub id: Option<String>,
    pub title: String,
    #[serde(default)]
    pub synopsis: Option<String>,
    #[serde(default)]
    pub genres: Option<String>,
    #[serde(default)]
    pub category: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct HistorySignal {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub media_id: Option<String>,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub embedding_b64: Option<String>,
    #[serde(default)]
    pub progress: f64,
    #[serde(default)]
    pub position_ms: i64,
    #[serde(default)]
    pub duration_ms: i64,
    #[serde(default)]
    pub is_completed: bool,
    #[serde(default)]
    pub is_favorite: bool,
    #[serde(default)]
    pub days_ago: f64,
    #[serde(default)]
    pub last_watched_ms: Option<i64>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct CandidateSignal {
    pub id: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub embedding_b64: Option<String>,
    #[serde(default)]
    pub rating: Option<f64>,
    #[serde(default)]
    pub quality: Option<String>,
    #[serde(default)]
    pub year: Option<String>,
    #[serde(default)]
    pub genres: Option<String>,
    #[serde(default)]
    pub synopsis: Option<String>,
    #[serde(default)]
    pub poster_url: Option<String>,
    #[serde(default)]
    pub banner_url: Option<String>,
    #[serde(default)]
    pub media_type: Option<String>,
    #[serde(default)]
    pub duration: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum EngineRequest {
    Ping,
    UnpackDatabase {
        input_path: String,
        output_path: String,
    },
    EvaluateJsonPath {
        json: serde_json::Value,
        path: String,
    },
    EvaluateTemplate {
        template: String,
        json: serde_json::Value,
        #[serde(default)]
        variables: HashMap<String, String>,
    },
    RewriteBdixUrl {
        url: String,
        #[serde(default)]
        rewrite_map: HashMap<String, String>,
    },
    FilterCheckCategory {
        #[serde(default)]
        id: Option<String>,
        name: String,
    },
    FilterCheckMedia {
        title: String,
        #[serde(default)]
        synopsis: Option<String>,
    },
    ComputeEmbedding {
        title: String,
        #[serde(default)]
        synopsis: Option<String>,
        #[serde(default)]
        genres: Option<String>,
        #[serde(default)]
        category: Option<String>,
    },
    ComputeBatchEmbeddings {
        items: Vec<EmbeddingInput>,
    },
    RankCompositeFeed {
        #[serde(default)]
        history: Vec<HistorySignal>,
        #[serde(default)]
        candidates: Vec<CandidateSignal>,
        #[serde(default = "default_feed_count")]
        count: usize,
        #[serde(default = "default_diversity_lambda")]
        diversity_lambda: f64,
    },
    FindRelatedItems {
        reference_id: String,
        reference_embedding_b64: String,
        #[serde(default)]
        candidates: Vec<CandidateSignal>,
        #[serde(default = "default_related_count")]
        count: usize,
    },
    PluginCategories {
        yaml_content: String,
        #[serde(default)]
        proxy_url: Option<String>,
    },
    PluginCatalog {
        yaml_content: String,
        category_id: String,
        #[serde(default = "default_page")]
        page: i32,
        #[serde(default)]
        proxy_url: Option<String>,
    },
    PluginSearch {
        yaml_content: String,
        query: String,
        #[serde(default)]
        proxy_url: Option<String>,
    },
    PluginResolve {
        yaml_content: String,
        media_id: String,
        #[serde(default)]
        proxy_url: Option<String>,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EngineResponse {
    pub ok: bool,
    pub data: Option<serde_json::Value>,
    pub error: Option<String>,
    pub logs: Vec<LogEntry>,
}

impl EngineResponse {
    pub fn success(data: serde_json::Value) -> Self {
        Self {
            ok: true,
            data: Some(data),
            error: None,
            logs: drain_logs(),
        }
    }

    pub fn failure(err: impl Into<String>) -> Self {
        Self {
            ok: false,
            data: None,
            error: Some(err.into()),
            logs: drain_logs(),
        }
    }
}
