use crate::logger::{drain_logs, log_error};
use crate::protocol::EngineResponse;
use std::any::Any;
use std::ffi::{c_char, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};

fn string_to_c_char(s: String) -> *mut c_char {
    let sanitized = if s.as_bytes().contains(&0) {
        s.replace('\0', "")
    } else {
        s
    };
    match CString::new(sanitized) {
        Ok(cstr) => cstr.into_raw(),
        Err(_) => std::ptr::null_mut(),
    }
}

fn panic_payload_message(payload: &(dyn Any + Send)) -> String {
    if let Some(msg) = payload.downcast_ref::<&str>() {
        (*msg).to_owned()
    } else if let Some(msg) = payload.downcast_ref::<String>() {
        msg.clone()
    } else {
        "Unknown panic payload".to_owned()
    }
}

fn serialize_response(resp: &EngineResponse) -> String {
    serde_json::to_string(resp).unwrap_or_else(|e| {
        format!(
            r#"{{"ok":false,"data":null,"error":"Serialization failure: {e}","logs":[]}}"#
        )
    })
}

pub(crate) fn invoke_guarded<F>(op: F) -> *mut c_char
where
    F: FnOnce() -> String,
{
    match catch_unwind(AssertUnwindSafe(op)) {
        Ok(json) => string_to_c_char(json),
        Err(payload) => {
            let panic_msg = panic_payload_message(payload.as_ref());
            let err_text = format!("Panic caught at FFI boundary: {panic_msg}");
            log_error(&err_text);
            let fallback = EngineResponse::failure(err_text);
            string_to_c_char(serialize_response(&fallback))
        }
    }
}

#[no_mangle]
pub extern "C" fn fensy_engine_version() -> *mut c_char {
    match catch_unwind(|| env!("CARGO_PKG_VERSION").to_owned()) {
        Ok(ver) => string_to_c_char(ver),
        Err(_) => std::ptr::null_mut(),
    }
}

/// Invokes the Fensy Rust engine with a NUL-terminated JSON `EngineRequest`.
///
/// # Safety
/// `req_ptr` must be either null or a valid pointer to a NUL-terminated C string
/// that remains valid for the duration of this call. The returned pointer must be
/// freed with [`fensy_engine_free_string`].
#[no_mangle]
#[allow(clippy::not_unsafe_ptr_arg_deref)]
pub extern "C" fn fensy_engine_invoke(req_ptr: *const c_char) -> *mut c_char {
    invoke_guarded(|| {
        if req_ptr.is_null() {
            log_error("fensy_engine_invoke received null request pointer");
            let resp = EngineResponse::failure("Null request pointer");
            return serialize_response(&resp);
        }

        // SAFETY: [Category 8 — FFI Boundary UB]
        // `req_ptr` was checked for null above; the C caller contract guarantees
        // a valid NUL-terminated string for the duration of this synchronous call.
        let c_str = unsafe { CStr::from_ptr(req_ptr) };
        match c_str.to_str() {
            Ok(raw_json) => crate::dispatch_json(raw_json),
            Err(utf8_err) => {
                let msg = format!("Invalid UTF-8 in request: {utf8_err}");
                log_error(&msg);
                let resp = EngineResponse::failure(msg);
                serialize_response(&resp)
            }
        }
    })
}

#[no_mangle]
pub extern "C" fn fensy_engine_drain_logs() -> *mut c_char {
    match catch_unwind(|| {
        let entries = drain_logs();
        serde_json::to_string(&entries).unwrap_or_else(|_| "[]".to_owned())
    }) {
        Ok(json) => string_to_c_char(json),
        Err(_) => string_to_c_char("[]".to_owned()),
    }
}

/// Frees a C string previously returned by `fensy_engine_version`,
/// `fensy_engine_invoke`, or `fensy_engine_drain_logs`.
///
/// # Safety
/// `ptr` must be either null or a pointer returned by one of this crate's FFI
/// functions that has not yet been freed.
#[no_mangle]
#[allow(clippy::not_unsafe_ptr_arg_deref)]
pub extern "C" fn fensy_engine_free_string(ptr: *mut c_char) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if ptr.is_null() {
            return;
        }
        // SAFETY: [Category 12 — Double Free / Invalid Free]
        // `ptr` is non-null (checked above) and originates from `CString::into_raw`
        // in this crate's FFI exports. Reclaiming ownership once drops the allocation.
        let _ = unsafe { CString::from_raw(ptr) };
    }));
}
