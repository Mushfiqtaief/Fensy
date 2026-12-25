pub mod catalog;
pub mod ffi;
pub mod logger;
pub mod plugin;
pub mod protocol;

use crate::logger::{log_error, log_info};
use crate::protocol::{EngineRequest, EngineResponse};

pub const ENGINE_VERSION: &str = env!("CARGO_PKG_VERSION");

pub fn dispatch(req: EngineRequest) -> EngineResponse {
    match req {
        EngineRequest::Ping => {
            log_info("Ping received");
            EngineResponse::success(serde_json::json!({
                "pong": true,
                "version": ENGINE_VERSION,
            }))
        }
        EngineRequest::UnpackDatabase { input_path, output_path } => {
            log_info(format!("Unpacking database: {input_path} -> {output_path}"));
            match crate::catalog::sync::unpack_database(&input_path, &output_path) {
                Ok(res) => {
                    log_info(format!(
                        "Database unpacked ({} bytes, sha256={})",
                        res.size_bytes, res.sha256_compressed
                    ));
                    EngineResponse::success(serde_json::to_value(res).unwrap_or_default())
                }
                Err(e) => {
                    log_error(format!("UnpackDatabase failed: {e}"));
                    EngineResponse::failure(e)
                }
            }
        }
        EngineRequest::EvaluateJsonPath { json, path } => {
            let value = crate::plugin::jsonpath::extract(&json, &path);
            EngineResponse::success(serde_json::json!({ "value": value }))
        }
        EngineRequest::EvaluateTemplate {
            template,
            json,
            variables,
        } => {
            let rendered = crate::plugin::jsonpath::evaluate_template(&template, &json, &variables);
            EngineResponse::success(serde_json::json!({ "rendered": rendered }))
        }
        EngineRequest::RewriteBdixUrl { url, rewrite_map } => {
            let rewritten = crate::plugin::bdix::rewrite_url(&url, &rewrite_map);
            EngineResponse::success(serde_json::json!({ "url": rewritten }))
        }
        EngineRequest::FilterCheckCategory { id, name } => {
            let blocked_id = crate::plugin::filter::is_blocked_category_id(id.as_deref());
            let non_video = crate::plugin::filter::is_non_video_category(&name);
            EngineResponse::success(serde_json::json!({
                "blocked": blocked_id || non_video,
                "blocked_id": blocked_id,
                "non_video_name": non_video,
            }))
        }
        EngineRequest::FilterCheckMedia { title, synopsis } => {
            let non_video = crate::plugin::filter::is_non_video_media(&title, synopsis.as_deref());
            EngineResponse::success(serde_json::json!({ "non_video": non_video }))
        }
        EngineRequest::ComputeEmbedding {
            title,
            synopsis,
            genres,
            category,
        } => {
            let emb = crate::catalog::ml::compute_embedding(
                &title,
                synopsis.as_deref(),
                genres.as_deref(),
                category.as_deref(),
            );
            EngineResponse::success(serde_json::json!({ "embedding_b64": emb }))
        }
        EngineRequest::ComputeBatchEmbeddings { items } => {
            log_info(format!("Computing batch embeddings for {} items", items.len()));
            let embeddings = crate::catalog::ml::compute_batch_embeddings(&items);
            EngineResponse::success(serde_json::json!({ "embeddings": embeddings }))
        }
        EngineRequest::RankCompositeFeed {
            history,
            candidates,
            count,
            diversity_lambda,
        } => {
            let ranked = crate::catalog::ml::rank_composite_feed(
                &history,
                &candidates,
                count,
                diversity_lambda,
            );
            log_info(format!(
                "Ranked {} composite feed items from {} candidates",
                ranked.len(),
                candidates.len()
            ));
            EngineResponse::success(serde_json::json!({ "items": ranked }))
        }
        EngineRequest::FindRelatedItems {
            reference_id,
            reference_embedding_b64,
            candidates,
            count,
        } => {
            let related = crate::catalog::ml::find_related_items(
                &reference_id,
                &reference_embedding_b64,
                &candidates,
                count,
            );
            EngineResponse::success(serde_json::json!({ "items": related }))
        }
        EngineRequest::PluginCategories {
            yaml_content,
            proxy_url,
        } => match crate::plugin::engine::YamlPluginEngine::from_yaml_str(
            &yaml_content,
            proxy_url.as_deref(),
        )
        .and_then(|mut eng| eng.get_categories())
        {
            Ok(categories) => EngineResponse::success(serde_json::json!({
                "categories": categories,
            })),
            Err(e) => {
                log_error(format!("PluginCategories failed: {e}"));
                EngineResponse::failure(e)
            }
        },
        EngineRequest::PluginCatalog {
            yaml_content,
            category_id,
            page,
            proxy_url,
        } => match crate::plugin::engine::YamlPluginEngine::from_yaml_str(
            &yaml_content,
            proxy_url.as_deref(),
        )
        .and_then(|mut eng| eng.get_catalog(&category_id, page))
        {
            Ok(items) => EngineResponse::success(serde_json::json!({
                "items": items,
            })),
            Err(e) => {
                log_error(format!("PluginCatalog failed: {e}"));
                EngineResponse::failure(e)
            }
        },
        EngineRequest::PluginSearch {
            yaml_content,
            query,
            proxy_url,
        } => match crate::plugin::engine::YamlPluginEngine::from_yaml_str(
            &yaml_content,
            proxy_url.as_deref(),
        )
        .and_then(|mut eng| eng.search(&query))
        {
            Ok(items) => EngineResponse::success(serde_json::json!({
                "items": items,
            })),
            Err(e) => {
                log_error(format!("PluginSearch failed: {e}"));
                EngineResponse::failure(e)
            }
        },
        EngineRequest::PluginResolve {
            yaml_content,
            media_id,
            proxy_url,
        } => match crate::plugin::engine::YamlPluginEngine::from_yaml_str(
            &yaml_content,
            proxy_url.as_deref(),
        )
        .and_then(|mut eng| eng.resolve(&media_id))
        {
            Ok(playable) => {
                EngineResponse::success(serde_json::to_value(playable).unwrap_or_default())
            }
            Err(e) => {
                log_error(format!("PluginResolve failed: {e}"));
                EngineResponse::failure(e)
            }
        },
    }
}

pub fn dispatch_json(raw_json: &str) -> String {
    if raw_json.contains("\"__panic_test\"") {
        panic!("Simulated internal engine panic");
    }

    let response = match serde_json::from_str::<EngineRequest>(raw_json) {
        Ok(req) => dispatch(req),
        Err(err) => {
            let msg = format!("Malformed EngineRequest JSON: {err}");
            log_error(&msg);
            EngineResponse::failure(msg)
        }
    };

    serde_json::to_string(&response).unwrap_or_else(|e| {
        format!(
            r#"{{"ok":false,"data":null,"error":"Failed to serialize EngineResponse: {e}","logs":[]}}"#
        )
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ffi::{
        fensy_engine_drain_logs, fensy_engine_free_string, fensy_engine_invoke,
        fensy_engine_version, invoke_guarded,
    };
    use crate::logger::{drain_logs, log_error, log_info, log_warn, LogEntry, MAX_LOG_ENTRIES};
    use std::ffi::{CStr, CString};
    use std::sync::Mutex;

    static TEST_MUTEX: Mutex<()> = Mutex::new(());

    unsafe fn take_c_string(ptr: *mut std::ffi::c_char) -> String {
        assert!(!ptr.is_null(), "Expected non-null C string pointer");
        // SAFETY: [Category 8 — FFI Boundary UB]
        // `ptr` is non-null and returned by an FFI function in this crate.
        let text = unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned();
        fensy_engine_free_string(ptr);
        text
    }

    #[test]
    fn test_version_c_abi() {
        let _guard = TEST_MUTEX.lock().unwrap_or_else(|p| p.into_inner());
        let ptr = fensy_engine_version();
        // SAFETY: `ptr` was allocated by `fensy_engine_version`.
        let version = unsafe { take_c_string(ptr) };
        assert_eq!(version, "2.2.0");
    }

    #[test]
    fn test_ping_via_ffi_invoke() {
        let _guard = TEST_MUTEX.lock().unwrap_or_else(|p| p.into_inner());
        let _ = drain_logs();

        let req = CString::new(r#"{"op":"ping"}"#).expect("valid CString");
        let resp_ptr = fensy_engine_invoke(req.as_ptr());
        // SAFETY: `resp_ptr` was allocated by `fensy_engine_invoke`.
        let resp_json = unsafe { take_c_string(resp_ptr) };

        let parsed: EngineResponse =
            serde_json::from_str(&resp_json).expect("valid EngineResponse JSON");
        assert!(parsed.ok);
        assert!(parsed.error.is_none());
        let data = parsed.data.expect("ping data present");
        assert_eq!(data.get("pong").and_then(|v| v.as_bool()), Some(true));
        assert_eq!(data.get("version").and_then(|v| v.as_str()), Some("2.2.0"));
        assert_eq!(parsed.logs.len(), 1);
        assert_eq!(parsed.logs[0].level, "INFO");
        assert_eq!(parsed.logs[0].tag, "RustEngine");
        assert_eq!(parsed.logs[0].message, "Ping received");
    }

    #[test]
    fn test_drain_logs_and_ring_buffer_cap() {
        let _guard = TEST_MUTEX.lock().unwrap_or_else(|p| p.into_inner());
        let _ = drain_logs();

        for i in 0..(MAX_LOG_ENTRIES + 25) {
            log_info(format!("entry-{i}"));
        }

        let logs_ptr = fensy_engine_drain_logs();
        // SAFETY: `logs_ptr` was allocated by `fensy_engine_drain_logs`.
        let logs_json = unsafe { take_c_string(logs_ptr) };
        let entries: Vec<LogEntry> =
            serde_json::from_str(&logs_json).expect("valid LogEntry array");

        assert_eq!(entries.len(), MAX_LOG_ENTRIES);
        assert_eq!(entries[0].message, "entry-25");
        assert_eq!(
            entries[MAX_LOG_ENTRIES - 1].message,
            format!("entry-{}", MAX_LOG_ENTRIES + 24)
        );

        let second_ptr = fensy_engine_drain_logs();
        // SAFETY: `second_ptr` was allocated by `fensy_engine_drain_logs`.
        let second_json = unsafe { take_c_string(second_ptr) };
        let empty_entries: Vec<LogEntry> =
            serde_json::from_str(&second_json).expect("valid empty LogEntry array");
        assert!(empty_entries.is_empty());

        log_warn("warn-msg");
        log_error("err-msg");
        let drained = drain_logs();
        assert_eq!(drained.len(), 2);
        assert_eq!(drained[0].level, "WARN");
        assert_eq!(drained[1].level, "ERROR");
    }

    #[test]
    fn test_malformed_json_and_null_ptr_handling() {
        let _guard = TEST_MUTEX.lock().unwrap_or_else(|p| p.into_inner());
        let _ = drain_logs();

        let bad_req = CString::new("{not_valid_json").expect("valid CString");
        let resp_ptr = fensy_engine_invoke(bad_req.as_ptr());
        // SAFETY: `resp_ptr` was allocated by `fensy_engine_invoke`.
        let resp_json = unsafe { take_c_string(resp_ptr) };
        let parsed: EngineResponse =
            serde_json::from_str(&resp_json).expect("valid EngineResponse JSON");
        assert!(!parsed.ok);
        assert!(parsed.data.is_none());
        let err_msg = parsed.error.expect("error message present");
        assert!(err_msg.contains("Malformed EngineRequest JSON"));
        assert!(!parsed.logs.is_empty());

        let null_resp_ptr = fensy_engine_invoke(std::ptr::null());
        // SAFETY: `null_resp_ptr` was allocated by `fensy_engine_invoke`.
        let null_resp_json = unsafe { take_c_string(null_resp_ptr) };
        let null_parsed: EngineResponse =
            serde_json::from_str(&null_resp_json).expect("valid EngineResponse JSON");
        assert!(!null_parsed.ok);
        assert_eq!(null_parsed.error.as_deref(), Some("Null request pointer"));

        fensy_engine_free_string(std::ptr::null_mut());
    }

    #[test]
    fn test_catch_unwind_panic_safety() {
        let _guard = TEST_MUTEX.lock().unwrap_or_else(|p| p.into_inner());
        let _ = drain_logs();

        let panic_req = CString::new(r#"{"op":"__panic_test"}"#).expect("valid CString");
        let resp_ptr = fensy_engine_invoke(panic_req.as_ptr());
        // SAFETY: `resp_ptr` was allocated by `fensy_engine_invoke`.
        let resp_json = unsafe { take_c_string(resp_ptr) };
        let parsed: EngineResponse =
            serde_json::from_str(&resp_json).expect("valid EngineResponse on panic");

        assert!(!parsed.ok);
        let err = parsed.error.expect("panic error captured");
        assert!(err.contains("Panic caught at FFI boundary"));
        assert!(err.contains("Simulated internal engine panic"));
        assert_eq!(parsed.logs.len(), 1);
        assert_eq!(parsed.logs[0].level, "ERROR");

        let direct_ptr = invoke_guarded(|| -> String {
            panic!("direct closure panic");
        });
        // SAFETY: `direct_ptr` was allocated by `invoke_guarded`.
        let direct_json = unsafe { take_c_string(direct_ptr) };
        let direct_parsed: EngineResponse =
            serde_json::from_str(&direct_json).expect("valid EngineResponse on direct panic");
        assert!(!direct_parsed.ok);
        assert!(direct_parsed
            .error
            .unwrap_or_default()
            .contains("direct closure panic"));
    }

    #[test]
    fn test_all_protocol_variants_roundtrip() {
        let samples = vec![
            r#"{"op":"ping"}"#,
            r#"{"op":"unpack_database","input_path":"a.db.zst","output_path":"a.db"}"#,
            r#"{"op":"evaluate_json_path","json":{"a":1},"path":"$.a"}"#,
            r#"{"op":"evaluate_template","template":"{a}","json":{"a":"v"},"variables":{}}"#,
            r#"{"op":"rewrite_bdix_url","url":"http://example.com","rewrite_map":{}}"#,
            r#"{"op":"filter_check_category","id":"1","name":"Movies"}"#,
            r#"{"op":"filter_check_media","title":"Dune (2024)","synopsis":"Sci-fi"}"#,
            r#"{"op":"compute_embedding","title":"Dune","synopsis":"Arrakis","genres":"Sci-Fi","category":"Movies"}"#,
            r#"{"op":"compute_batch_embeddings","items":[{"title":"Dune"}]}"#,
            r#"{"op":"rank_composite_feed","history":[],"candidates":[],"count":10,"diversity_lambda":0.65}"#,
            r#"{"op":"find_related_items","reference_id":"1","reference_embedding_b64":"","candidates":[],"count":5}"#,
            r#"{"op":"plugin_categories","yaml_content":"id: test","proxy_url":null}"#,
            r#"{"op":"plugin_catalog","yaml_content":"id: test","category_id":"1","page":1,"proxy_url":null}"#,
            r#"{"op":"plugin_search","yaml_content":"id: test","query":"dune","proxy_url":null}"#,
            r#"{"op":"plugin_resolve","yaml_content":"id: test","media_id":"10","proxy_url":null}"#,
        ];

        for raw in samples {
            let req: EngineRequest =
                serde_json::from_str(raw).expect("variant should deserialize");
            let reserialized = serde_json::to_string(&req).expect("variant should serialize");
            assert!(reserialized.contains("\"op\":"));
        }
    }
}
