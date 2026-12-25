use serde_json::Value;
use std::collections::HashMap;

pub fn value_to_string(val: &Value) -> Option<String> {
    match val {
        Value::Null => None,
        Value::String(s) => Some(s.clone()),
        Value::Number(n) => Some(n.to_string()),
        Value::Bool(b) => Some(b.to_string()),
        other => Some(other.to_string()),
    }
}

pub fn extract(json: &Value, path: &str) -> Value {
    JsonPathEvaluator::extract(json, path)
}

pub fn evaluate_template(
    template: &str,
    json: &Value,
    variables: &HashMap<String, String>,
) -> String {
    JsonPathEvaluator::evaluate_template(template, json, variables)
}

pub struct JsonPathEvaluator;

impl JsonPathEvaluator {
    pub fn value_to_string(val: &Value) -> Option<String> {
        value_to_string(val)
    }

    pub fn extract(json: &Value, path: &str) -> Value {
        if json.is_null() {
            return Value::Null;
        }
        let trimmed = path.trim();
        if trimmed == "$" || trimmed.is_empty() {
            return json.clone();
        }

        let stripped = if let Some(rest) = trimmed.strip_prefix("$.") {
            rest
        } else if let Some(rest) = trimmed.strip_prefix('$') {
            rest
        } else {
            trimmed
        };

        let bracket_normalized = normalize_brackets(stripped);
        let normalized = bracket_normalized
            .strip_prefix('.')
            .unwrap_or(&bracket_normalized);

        let segments: Vec<&str> = normalized.split('.').collect();

        if segments.contains(&"*") {
            return Value::Array(walk_wildcard(json, &segments, 0));
        }

        let mut current = json;
        for segment in segments {
            if current.is_null() {
                return Value::Null;
            }
            match current {
                Value::Object(map) => {
                    let Some(next) = map.get(segment) else {
                        return Value::Null;
                    };
                    current = next;
                }
                Value::Array(arr) => {
                    let Ok(idx) = segment.parse::<usize>() else {
                        return Value::Null;
                    };
                    let Some(next) = arr.get(idx) else {
                        return Value::Null;
                    };
                    current = next;
                }
                _ => return Value::Null,
            }
        }

        current.clone()
    }

    pub fn evaluate_template(
        template: &str,
        json: &Value,
        variables: &HashMap<String, String>,
    ) -> String {
        let mut out = String::with_capacity(template.len());
        let bytes = template.as_bytes();
        let mut i = 0;

        while i < bytes.len() {
            if bytes[i] == b'{' {
                if let Some(rel_end) = template[i + 1..].find('}') {
                    let raw_key = &template[i + 1..i + 1 + rel_end];
                    let key = raw_key.trim();
                    if key.starts_with('$') {
                        let extracted = Self::extract(json, key);
                        if let Some(s) = value_to_string(&extracted) {
                            out.push_str(&s);
                        }
                        i += 1 + rel_end + 1;
                        continue;
                    }
                    if let Some(val) = variables.get(key) {
                        out.push_str(val);
                        i += 1 + rel_end + 1;
                        continue;
                    }
                    out.push_str(&template[i..i + 1 + rel_end + 1]);
                    i += 1 + rel_end + 1;
                    continue;
                }
            }
            if let Some(ch) = template[i..].chars().next() {
                out.push(ch);
                i += ch.len_utf8();
            } else {
                break;
            }
        }

        out
    }
}

fn normalize_brackets(input: &str) -> String {
    let mut out = String::with_capacity(input.len() + 4);
    let bytes = input.as_bytes();
    let mut i = 0;

    while i < bytes.len() {
        if bytes[i] == b'[' {
            if let Some(rel_end) = input[i + 1..].find(']') {
                let inner = &input[i + 1..i + 1 + rel_end];
                if inner == "*" {
                    out.push_str(".*");
                    i += 1 + rel_end + 1;
                    continue;
                }
                if !inner.is_empty() && inner.bytes().all(|b| b.is_ascii_digit()) {
                    out.push('.');
                    out.push_str(inner);
                    i += 1 + rel_end + 1;
                    continue;
                }
            }
        }
        if let Some(ch) = input[i..].chars().next() {
            out.push(ch);
            i += ch.len_utf8();
        } else {
            break;
        }
    }

    out
}

fn walk_wildcard(current: &Value, segments: &[&str], index: usize) -> Vec<Value> {
    let mut cur = current;

    for (i, &segment) in segments.iter().enumerate().skip(index) {
        if segment == "*" {
            if cur.is_null() {
                return Vec::new();
            }
            let mut results = Vec::new();
            match cur {
                Value::Array(arr) => {
                    for element in arr {
                        results.extend(walk_wildcard(element, segments, i + 1));
                    }
                }
                other => {
                    results.extend(walk_wildcard(other, segments, i + 1));
                }
            }
            return results;
        }

        if cur.is_null() {
            return Vec::new();
        }
        match cur {
            Value::Object(map) => {
                let Some(next) = map.get(segment) else {
                    return Vec::new();
                };
                cur = next;
            }
            Value::Array(arr) => {
                let Ok(idx) = segment.parse::<usize>() else {
                    return Vec::new();
                };
                let Some(next) = arr.get(idx) else {
                    return Vec::new();
                };
                cur = next;
            }
            _ => return Vec::new(),
        }
        if cur.is_null() {
            return Vec::new();
        }
    }

    if cur.is_null() {
        return Vec::new();
    }
    match cur {
        Value::Array(arr) => arr.clone(),
        other => vec![other.clone()],
    }
}
