use crate::protocol::{CandidateSignal, EmbeddingInput, HistorySignal};
use base64::engine::general_purpose::{STANDARD, STANDARD_NO_PAD};
use base64::Engine as _;
use md5::{Digest, Md5};
use regex::Regex;
use std::collections::HashSet;
use std::sync::OnceLock;
use std::time::{SystemTime, UNIX_EPOCH};

const HALF_LIFE_DAYS: f64 = 14.0;
const STOPWORDS: &[&str] = &[
    "the", "and", "for", "with", "from", "that", "this", "into", "over", "under", "after",
    "before", "about", "when", "where", "while", "your", "their", "have", "will", "are", "was",
    "were", "been", "being", "has", "had", "but", "not", "you", "all", "any", "can", "her", "his",
    "its", "our", "out", "who", "what", "which", "how", "why",
];

#[derive(Debug, Clone, PartialEq)]
pub struct DualClusterProfile {
    pub primary: [f32; 64],
    pub secondary: [f32; 64],
    pub negative_vectors: Vec<[f32; 64]>,
    pub has_profile: bool,
}

impl DualClusterProfile {
    pub const fn empty() -> Self {
        Self {
            primary: [0.0; 64],
            secondary: [0.0; 64],
            negative_vectors: Vec::new(),
            has_profile: false,
        }
    }
}

fn current_utc_year() -> i32 {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_secs());
    let days = (secs / 86_400) as i64 + 719_468;
    let era = if days >= 0 { days } else { days - 146_096 } / 146_097;
    let doe = (days - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let year = y + i64::from(mp >= 10);
    if (1970..=2100).contains(&year) {
        year as i32
    } else {
        2026
    }
}

pub fn bytes_to_f32_64(blob: &[u8]) -> Option<[f32; 64]> {
    if blob.len() != 256 {
        return None;
    }
    let mut out = [0.0f32; 64];
    for (i, chunk) in blob.chunks_exact(4).enumerate() {
        out[i] = f32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]);
    }
    Some(out)
}

pub fn f32_64_to_bytes(vec: &[f32; 64]) -> Vec<u8> {
    let mut out = Vec::with_capacity(256);
    for &val in vec {
        out.extend_from_slice(&val.to_le_bytes());
    }
    out
}

pub fn decode_embedding_b64(b64: &str) -> Option<[f32; 64]> {
    let trimmed = b64.trim();
    if trimmed.is_empty() {
        return None;
    }
    let bytes = STANDARD
        .decode(trimmed)
        .or_else(|_| STANDARD_NO_PAD.decode(trimmed))
        .ok()?;
    bytes_to_f32_64(&bytes)
}

pub fn encode_embedding_b64(vec: &[f32; 64]) -> String {
    STANDARD.encode(f32_64_to_bytes(vec))
}

pub fn cosine_similarity(a: &[f32; 64], b: &[f32; 64]) -> f64 {
    let mut dot = [0.0f64; 4];
    let mut norm_a = [0.0f64; 4];
    let mut norm_b = [0.0f64; 4];

    for (ca, cb) in a.chunks_exact(4).zip(b.chunks_exact(4)) {
        for lane in 0..4 {
            let va = f64::from(ca[lane]);
            let vb = f64::from(cb[lane]);
            dot[lane] += va * vb;
            norm_a[lane] += va * va;
            norm_b[lane] += vb * vb;
        }
    }

    let sum_dot = dot[0] + dot[1] + dot[2] + dot[3];
    let sum_a = norm_a[0] + norm_a[1] + norm_a[2] + norm_a[3];
    let sum_b = norm_b[0] + norm_b[1] + norm_b[2] + norm_b[3];
    if sum_a <= 0.0 || sum_b <= 0.0 {
        return 0.0;
    }
    (sum_dot / (sum_a.sqrt() * sum_b.sqrt())).clamp(-1.0, 1.0)
}

pub fn cosine_similarity_bytes(blob_a: &[u8], blob_b: &[u8]) -> f64 {
    match (bytes_to_f32_64(blob_a), bytes_to_f32_64(blob_b)) {
        (Some(a), Some(b)) => cosine_similarity(&a, &b),
        _ => 0.0,
    }
}

pub fn compute_centroid(vectors: &[[f32; 64]], weights: &[f64]) -> [f32; 64] {
    if vectors.is_empty() || vectors.len() != weights.len() {
        return [0.0; 64];
    }
    let mut sum = [0.0f64; 64];
    let mut total_weight = 0.0f64;

    for (vec, &w) in vectors.iter().zip(weights.iter()) {
        if w == 0.0 {
            continue;
        }
        for (s, &v) in sum.iter_mut().zip(vec.iter()) {
            *s += f64::from(v) * w;
        }
        total_weight += w.abs();
    }

    if total_weight <= 0.0 {
        return [0.0; 64];
    }

    let norm = sum.iter().map(|x| x * x).sum::<f64>().sqrt();
    let mut out = [0.0f32; 64];
    if norm > 0.0 {
        for (o, &s) in out.iter_mut().zip(sum.iter()) {
            *o = (s / norm) as f32;
        }
    }
    out
}

pub fn parse_year(raw_year: Option<&str>, title: Option<&str>, fallback_year: Option<i32>) -> i32 {
    static YEAR_RE: OnceLock<Regex> = OnceLock::new();
    let re = YEAR_RE.get_or_init(|| Regex::new(r"\b(19\d\d|20\d\d)\b").expect("valid regex"));
    let curr = current_utc_year();
    let default_year = fallback_year.unwrap_or(curr - 10);

    for candidate in [raw_year, title].into_iter().flatten() {
        let trimmed = candidate.trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Some(caps) = re.captures(trimmed) {
            if let Some(m) = caps.get(1) {
                if let Ok(parsed) = m.as_str().parse::<i32>() {
                    if (1900..=curr + 2).contains(&parsed) {
                        return parsed;
                    }
                }
            }
        }
    }
    default_year
}

fn hash_feature_into(vec: &mut [f32; 64], feature: &str, weight: f32) {
    let digest = Md5::digest(feature.as_bytes());
    let b1 = (u32::from_le_bytes([digest[0], digest[1], digest[2], digest[3]]) as usize) % 64;
    let s1 = if (digest[4] & 1) == 0 { 1.0f32 } else { -1.0f32 };
    let b2 = (u32::from_le_bytes([digest[8], digest[9], digest[10], digest[11]]) as usize) % 64;
    let s2 = if (digest[12] & 1) == 0 { 1.0f32 } else { -1.0f32 };
    vec[b1] += s1 * weight;
    vec[b2] += s2 * (weight * 0.7);
}

fn tokenize_and_accumulate(vec: &mut [f32; 64], text: &str, weight: f32, bigram_weight: f32) {
    let tokens: Vec<String> = text
        .to_lowercase()
        .split(|c: char| !c.is_alphanumeric())
        .filter(|t| t.len() >= 2 && !STOPWORDS.contains(t))
        .map(str::to_owned)
        .collect();

    for tok in &tokens {
        hash_feature_into(vec, tok, weight);
        if tok.len() >= 5 {
            let prefix: String = tok.chars().take(4).collect();
            hash_feature_into(vec, &format!("stem:{prefix}"), weight * 0.6);
        }
    }
    for pair in tokens.windows(2) {
        hash_feature_into(vec, &format!("bi:{}_{}", pair[0], pair[1]), bigram_weight);
    }
}

pub fn compute_embedding_vec(
    title: &str,
    synopsis: Option<&str>,
    genres: Option<&str>,
    category: Option<&str>,
) -> [f32; 64] {
    let mut vec = [0.0f32; 64];
    tokenize_and_accumulate(&mut vec, title, 3.0, 2.0);
    if let Some(g) = genres {
        tokenize_and_accumulate(&mut vec, g, 2.5, 2.0);
    }
    if let Some(c) = category {
        tokenize_and_accumulate(&mut vec, c, 2.0, 2.0);
    }
    if let Some(s) = synopsis {
        tokenize_and_accumulate(&mut vec, s, 1.0, 2.0);
    }

    let mut norm_sq = vec.iter().map(|&x| f64::from(x) * f64::from(x)).sum::<f64>();
    if norm_sq <= 0.0 && !title.trim().is_empty() {
        hash_feature_into(&mut vec, &title.trim().to_lowercase(), 1.0);
        norm_sq = vec.iter().map(|&x| f64::from(x) * f64::from(x)).sum::<f64>();
    }
    let norm = norm_sq.sqrt();
    if norm > 0.0 {
        for v in &mut vec {
            *v = (f64::from(*v) / norm) as f32;
        }
    }
    vec
}

pub fn compute_embedding(
    title: &str,
    synopsis: Option<&str>,
    genres: Option<&str>,
    category: Option<&str>,
) -> String {
    encode_embedding_b64(&compute_embedding_vec(title, synopsis, genres, category))
}

pub fn compute_batch_embeddings(items: &[EmbeddingInput]) -> Vec<String> {
    items
        .iter()
        .map(|item| {
            compute_embedding(
                &item.title,
                item.synopsis.as_deref(),
                item.genres.as_deref(),
                item.category.as_deref(),
            )
        })
        .collect()
}

fn effective_progress(h: &HistorySignal) -> f64 {
    if h.progress > 0.0 {
        h.progress
    } else if h.duration_ms > 0 && h.position_ms > 0 {
        (h.position_ms as f64 / h.duration_ms as f64).clamp(0.0, 1.0)
    } else {
        0.0
    }
}

pub fn build_dual_centroids(history: &[HistorySignal]) -> DualClusterProfile {
    let mut pos_vectors = Vec::<[f32; 64]>::new();
    let mut pos_weights = Vec::<f64>::new();
    let mut neg_vectors = Vec::<[f32; 64]>::new();
    let decay_lambda = std::f64::consts::LN_2 / HALF_LIFE_DAYS;
    let now_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0i64, |d| d.as_millis() as i64);

    for h in history {
        let Some(vec) = h.embedding_b64.as_deref().and_then(decode_embedding_b64) else {
            continue;
        };
        let days = if h.days_ago > 0.0 {
            h.days_ago
        } else if let Some(ts) = h.last_watched_ms.filter(|&t| t > 0 && now_ms > t) {
            (now_ms - ts) as f64 / 86_400_000.0
        } else {
            0.0
        };
        let time_decay = (-decay_lambda * days.clamp(0.0, 90.0)).exp();
        let prog = effective_progress(h);
        let fav_mult = if h.is_favorite { 1.6 } else { 1.0 };

        if h.is_completed || prog >= 0.85 {
            pos_vectors.push(vec);
            pos_weights.push(1.5 * fav_mult * time_decay);
        } else if h.is_favorite {
            pos_vectors.push(vec);
            pos_weights.push(1.6 * time_decay);
        } else if prog < 0.05 && (h.duration_ms >= 1_800_000 || h.position_ms > 60_000) {
            neg_vectors.push(vec);
            pos_vectors.push(vec);
            pos_weights.push(-0.6 * time_decay);
        } else if prog >= 0.25 {
            pos_vectors.push(vec);
            pos_weights.push((0.8 + prog * 0.5) * time_decay);
        } else {
            pos_vectors.push(vec);
            pos_weights.push(0.4 * time_decay);
        }
    }

    let pure_pos: Vec<usize> = pos_weights
        .iter()
        .enumerate()
        .filter_map(|(i, &w)| (w > 0.0).then_some(i))
        .collect();

    if pure_pos.is_empty() {
        return DualClusterProfile {
            negative_vectors: neg_vectors,
            ..DualClusterProfile::empty()
        };
    }

    if pure_pos.len() == 1 {
        let single = compute_centroid(&pos_vectors, &pos_weights);
        return DualClusterProfile {
            primary: single,
            secondary: single,
            negative_vectors: neg_vectors,
            has_profile: true,
        };
    }

    let mut seed_a = pure_pos[0];
    let mut seed_b = pure_pos[1];
    let mut min_sim = 1.0f64;
    for (i, &idx_i) in pure_pos.iter().enumerate() {
        for &idx_j in &pure_pos[i + 1..] {
            let sim = cosine_similarity(&pos_vectors[idx_i], &pos_vectors[idx_j]);
            if sim < min_sim {
                min_sim = sim;
                seed_a = idx_i;
                seed_b = idx_j;
            }
        }
    }

    if min_sim > 0.85 {
        let single = compute_centroid(&pos_vectors, &pos_weights);
        return DualClusterProfile {
            primary: single,
            secondary: single,
            negative_vectors: neg_vectors,
            has_profile: true,
        };
    }

    let mut c1 = pos_vectors[seed_a];
    let mut c2 = pos_vectors[seed_b];
    for _ in 0..8 {
        let (mut v1, mut w1, mut v2, mut w2) = (Vec::new(), Vec::new(), Vec::new(), Vec::new());
        for (vec, &w) in pos_vectors.iter().zip(pos_weights.iter()) {
            if cosine_similarity(vec, &c1) >= cosine_similarity(vec, &c2) {
                v1.push(*vec);
                w1.push(w);
            } else {
                v2.push(*vec);
                w2.push(w);
            }
        }
        if !v1.is_empty() {
            c1 = compute_centroid(&v1, &w1);
        }
        if !v2.is_empty() {
            c2 = compute_centroid(&v2, &w2);
        }
    }

    let (mut weight1, mut weight2) = (0.0f64, 0.0f64);
    for (vec, &w) in pos_vectors.iter().zip(pos_weights.iter()) {
        if cosine_similarity(vec, &c1) >= cosine_similarity(vec, &c2) {
            weight1 += w;
        } else {
            weight2 += w;
        }
    }

    let (primary, secondary) = if weight1 >= weight2 { (c1, c2) } else { (c2, c1) };
    DualClusterProfile {
        primary,
        secondary,
        negative_vectors: neg_vectors,
        has_profile: true,
    }
}

pub fn extract_franchise_root(title: &str) -> String {
    if title.trim().is_empty() {
        return String::new();
    }
    static YEAR_PAREN_RE: OnceLock<Regex> = OnceLock::new();
    static BRACKET_RE: OnceLock<Regex> = OnceLock::new();
    static TAG_RE: OnceLock<Regex> = OnceLock::new();
    static SEP_RE: OnceLock<Regex> = OnceLock::new();
    static NUM_RE: OnceLock<Regex> = OnceLock::new();

    let year_re = YEAR_PAREN_RE.get_or_init(|| Regex::new(r"(?i)\((?:19|20)\d\d\)").unwrap());
    let bracket_re = BRACKET_RE.get_or_init(|| Regex::new(r"\[.*?\]").unwrap());
    let tag_re = TAG_RE.get_or_init(|| {
        Regex::new(r"(?i)\b(?:1080p|720p|2160p|4k|uhd|web-dl|bluray|hdrip|dual\s+audio)\b")
            .unwrap()
    });
    let sep_re = SEP_RE.get_or_init(|| {
        Regex::new(r"(?i)^(.+?)(?:\s*:\s*|\s+[\-–—\|]\s+|\s+(?:Season|S\d+|Part|Chapter|Vol|Episode)\b)").unwrap()
    });
    let num_re = NUM_RE.get_or_init(|| {
        Regex::new(r"(?i)^(.+?)(?:\s+(?:\d+|I|II|III|IV|V|VI|VII|VIII|IX|X))\b").unwrap()
    });

    let step1 = year_re.replace_all(title, "");
    let step2 = bracket_re.replace_all(&step1, "");
    let clean = tag_re.replace_all(&step2, "").trim().to_owned();

    for re in [sep_re, num_re] {
        if let Some(caps) = re.captures(&clean) {
            if let Some(m) = caps.get(1) {
                let root = m.as_str().trim();
                if root.len() >= 3 {
                    return root.to_lowercase();
                }
            }
        }
    }
    clean.to_lowercase()
}

pub fn rank_composite_feed(
    history: &[HistorySignal],
    candidates: &[CandidateSignal],
    count: usize,
    diversity_lambda: f64,
) -> Vec<CandidateSignal> {
    if candidates.is_empty() || count == 0 {
        return Vec::new();
    }

    let mut exclude_ids = HashSet::<String>::new();
    let mut franchise_anchors = HashSet::<String>::new();
    for h in history {
        let m_id = h
            .media_id
            .as_deref()
            .filter(|s| !s.is_empty())
            .unwrap_or(&h.id);
        if (h.is_completed || effective_progress(h) >= 0.85) && !m_id.is_empty() {
            exclude_ids.insert(m_id.to_owned());
        }
        let root = extract_franchise_root(&h.title);
        if !root.is_empty() {
            franchise_anchors.insert(root);
        }
    }

    let profile = build_dual_centroids(history);
    let current_year = current_utc_year();

    struct ScoredCandidate {
        item: CandidateSignal,
        vec: Option<[f32; 64]>,
        relevance: f64,
        is_serendipity: bool,
    }

    let mut remaining: Vec<ScoredCandidate> = candidates
        .iter()
        .filter(|c| c.id.is_empty() || !exclude_ids.contains(&c.id))
        .map(|c| {
            let c_vec = c.embedding_b64.as_deref().and_then(decode_embedding_b64);
            let mut vector_score = 0.5f64;
            let mut is_serendipity = false;

            if profile.has_profile {
                if let Some(ref v) = c_vec {
                    let sim1 = cosine_similarity(v, &profile.primary);
                    let sim2 = cosine_similarity(v, &profile.secondary);
                    vector_score = sim1.max(sim2);
                    for neg in &profile.negative_vectors {
                        if cosine_similarity(v, neg) > 0.70 {
                            vector_score -= 0.60;
                            break;
                        }
                    }
                    if sim1 < 0.35 && sim2 < 0.35 && c.rating.unwrap_or(0.0) >= 7.5 {
                        is_serendipity = true;
                    }
                }
            }

            let norm_rating = c
                .rating
                .filter(|&r| r > 0.0)
                .map_or(0.6, |r| (r / 10.0).clamp(0.0, 1.0));
            let q_upper = c.quality.as_deref().unwrap_or("").to_uppercase();
            let q_bonus = if q_upper.contains("4K") || q_upper.contains("2160P") {
                0.10
            } else if q_upper.contains("1080P") {
                0.05
            } else {
                0.0
            };
            let rating_score = (norm_rating + q_bonus).clamp(0.0, 1.0);

            let year = parse_year(c.year.as_deref(), Some(&c.title), None);
            let years_ago = f64::from((current_year - year).clamp(0, 30));
            let recency_score = (-std::f64::consts::LN_2 / 6.0 * years_ago).exp();

            let franchise_bonus = if !franchise_anchors.is_empty()
                && franchise_anchors.contains(&extract_franchise_root(&c.title))
            {
                1.0
            } else {
                0.0
            };

            let relevance = (0.50 * vector_score)
                + (0.20 * rating_score)
                + (0.15 * recency_score)
                + (0.15 * franchise_bonus);

            ScoredCandidate {
                item: c.clone(),
                vec: c_vec,
                relevance,
                is_serendipity,
            }
        })
        .collect();

    let mut selected = Vec::<ScoredCandidate>::with_capacity(count.min(remaining.len()));
    while selected.len() < count && !remaining.is_empty() {
        let is_serendipity_slot = !selected.is_empty() && (selected.len() % 6 == 0);
        let saturated_genre = if selected.len() >= 2 {
            let g1 = selected[selected.len() - 1].item.genres.as_deref().unwrap_or("");
            let g2 = selected[selected.len() - 2].item.genres.as_deref().unwrap_or("");
            (!g1.is_empty() && g1 == g2).then_some(g1.to_owned())
        } else {
            None
        };

        let mut best_idx = None;
        let mut best_mmr = f64::NEG_INFINITY;

        for (idx, cand) in remaining.iter().enumerate() {
            if is_serendipity_slot && cand.is_serendipity {
                best_idx = Some(idx);
                break;
            }
            let max_sim = cand.vec.as_ref().map_or(0.0, |cv| {
                selected
                    .iter()
                    .filter_map(|s| s.vec.as_ref())
                    .map(|sv| cosine_similarity(cv, sv))
                    .fold(0.0f64, f64::max)
            });

            let mut mmr =
                (diversity_lambda * cand.relevance) - ((1.0 - diversity_lambda) * max_sim);
            if let Some(ref sat) = saturated_genre {
                if cand.item.genres.as_deref() == Some(sat.as_str()) {
                    mmr -= 0.35;
                }
            }
            if mmr > best_mmr {
                best_mmr = mmr;
                best_idx = Some(idx);
            }
        }

        if let Some(idx) = best_idx {
            selected.push(remaining.remove(idx));
        } else {
            break;
        }
    }

    selected.into_iter().map(|s| s.item).collect()
}

pub fn find_related_items(
    reference_id: &str,
    reference_embedding_b64: &str,
    candidates: &[CandidateSignal],
    count: usize,
) -> Vec<CandidateSignal> {
    if candidates.is_empty() || count == 0 {
        return Vec::new();
    }
    let ref_vec = decode_embedding_b64(reference_embedding_b64).or_else(|| {
        candidates
            .iter()
            .find(|c| !reference_id.is_empty() && c.id == reference_id)
            .and_then(|c| c.embedding_b64.as_deref())
            .and_then(decode_embedding_b64)
    });
    let Some(ref_vec) = ref_vec else {
        return Vec::new();
    };

    let mut scored: Vec<(f64, &CandidateSignal)> = candidates
        .iter()
        .filter(|c| reference_id.is_empty() || c.id != reference_id)
        .filter_map(|c| {
            let v = c.embedding_b64.as_deref().and_then(decode_embedding_b64)?;
            Some((cosine_similarity(&ref_vec, &v), c))
        })
        .collect();

    scored.sort_by(|a, b| b.0.partial_cmp(&a.0).unwrap_or(std::cmp::Ordering::Equal));
    scored.into_iter().take(count).map(|(_, c)| c.clone()).collect()
}
