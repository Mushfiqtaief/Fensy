use fensy_engine::catalog::ml::{
    build_dual_centroids, compute_batch_embeddings, compute_centroid, compute_embedding,
    compute_embedding_vec, cosine_similarity, cosine_similarity_bytes, decode_embedding_b64,
    encode_embedding_b64, extract_franchise_root, find_related_items, parse_year,
    rank_composite_feed,
};
use fensy_engine::catalog::sync::unpack_database;
use fensy_engine::protocol::{CandidateSignal, EmbeddingInput, HistorySignal};
use flate2::write::GzEncoder;
use flate2::Compression;
use std::fs;
use std::io::Write as _;

fn make_vec(val: f32) -> [f32; 64] {
    let mut v = [0.0f32; 64];
    for (i, item) in v.iter_mut().enumerate() {
        *item = val + (i as f32) * 0.01;
    }
    v
}

#[test]
fn test_unpack_database_raw_gzip_and_corrupt_rejection() {
    let tmp = std::env::temp_dir().join(format!("fensy_sync_test_{}", std::process::id()));
    let _ = fs::remove_dir_all(&tmp);
    fs::create_dir_all(&tmp).expect("create temp dir");

    let mut sqlite_payload = b"SQLite format 3\0".to_vec();
    sqlite_payload.extend_from_slice(&[0x42u8; 4096]);

    // 1. Raw SQLite unpack
    let raw_in = tmp.join("raw.db");
    let raw_out = tmp.join("raw_out.db");
    fs::write(&raw_in, &sqlite_payload).expect("write raw sqlite");
    let res_raw = unpack_database(
        raw_in.to_str().expect("path"),
        raw_out.to_str().expect("path"),
    )
    .expect("unpack raw sqlite");
    assert_eq!(res_raw.size_bytes, sqlite_payload.len() as u64);
    assert_eq!(res_raw.sha256_compressed.len(), 64);
    assert_eq!(fs::read(&raw_out).expect("read out"), sqlite_payload);

    // 2. Gzip SQLite unpack
    let gz_in = tmp.join("compressed.db.gz");
    let gz_out = tmp.join("gz_out.db");
    {
        let f = fs::File::create(&gz_in).expect("create gz");
        let mut enc = GzEncoder::new(f, Compression::fast());
        enc.write_all(&sqlite_payload).expect("write gz");
        enc.finish().expect("finish gz");
    }
    let res_gz = unpack_database(
        gz_in.to_str().expect("path"),
        gz_out.to_str().expect("path"),
    )
    .expect("unpack gzip sqlite");
    assert_eq!(res_gz.size_bytes, sqlite_payload.len() as u64);
    assert_ne!(res_gz.sha256_compressed, res_raw.sha256_compressed);
    assert_eq!(fs::read(&gz_out).expect("read gz out"), sqlite_payload);

    // 3. Corrupt non-SQLite rejection
    let bad_in = tmp.join("corrupt.bin");
    let bad_out = tmp.join("bad_out.db");
    fs::write(&bad_in, b"<html>Not a database</html>").expect("write corrupt");
    let err = unpack_database(
        bad_in.to_str().expect("path"),
        bad_out.to_str().expect("path"),
    )
    .expect_err("corrupt file must be rejected");
    assert!(err.contains("SQLite format 3"));
    assert!(!bad_out.exists());

    // 4. Real dist/circleftp.db.zst unpack if present in repo
    let repo_zst = std::path::Path::new("../../tools/indexer/dist/circleftp.db.zst");
    if repo_zst.exists() {
        let zst_out = tmp.join("circleftp_unpacked.db");
        let zst_res = unpack_database(
            repo_zst.to_str().expect("path"),
            zst_out.to_str().expect("path"),
        )
        .expect("unpack real zstd database");
        assert!(zst_res.size_bytes > 100_000);
        assert_eq!(zst_res.sha256_compressed.len(), 64);
    }

    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn test_cosine_similarity_and_centroid() {
    let a = make_vec(1.0);
    let b = make_vec(1.0);
    let mut neg = [0.0f32; 64];
    for i in 0..64 {
        neg[i] = -a[i];
    }

    assert!((cosine_similarity(&a, &b) - 1.0).abs() < 1e-6);
    assert!((cosine_similarity(&a, &neg) + 1.0).abs() < 1e-6);

    let b64 = encode_embedding_b64(&a);
    let decoded = decode_embedding_b64(&b64).expect("decode b64");
    assert!((cosine_similarity(&a, &decoded) - 1.0).abs() < 1e-6);

    let c = compute_centroid(&[a, b], &[1.0, 2.0]);
    assert!((cosine_similarity(&a, &c) - 1.0).abs() < 1e-5);
    assert_eq!(cosine_similarity_bytes(&[1, 2, 3], &[1, 2, 3]), 0.0);
}

#[test]
fn test_extract_franchise_root_and_parse_year() {
    assert_eq!(extract_franchise_root("Dune: Part Two (2024) [1080p]"), "dune");
    assert_eq!(extract_franchise_root("John Wick 4"), "john wick");
    assert_eq!(extract_franchise_root("Lucifer Season 6"), "lucifer");
    assert_eq!(parse_year(Some("2021-04-15"), None, Some(2000)), 2021);
    assert_eq!(parse_year(None, Some("Oppenheimer (2023)"), Some(2000)), 2023);
}

#[test]
fn test_on_device_feature_hash_embeddings_similarity() {
    let scifi_1 = compute_embedding_vec(
        "Interstellar Space Odyssey",
        Some("Astronauts travel through a wormhole in space to save humanity"),
        Some("Sci-Fi, Adventure"),
        Some("Hollywood Movies"),
    );
    let scifi_2 = compute_embedding_vec(
        "Space Odyssey: Wormhole Mission",
        Some("A crew of astronauts explores deep space and black holes"),
        Some("Sci-Fi, Adventure"),
        Some("Hollywood Movies"),
    );
    let cooking = compute_embedding_vec(
        "Italian Pasta Kitchen Baking",
        Some("Chef prepares fresh tomato pasta recipes and desserts in Rome"),
        Some("Documentary, Food"),
        Some("TV Shows"),
    );

    let sim_scifi = cosine_similarity(&scifi_1, &scifi_2);
    let sim_unrelated = cosine_similarity(&scifi_1, &cooking);
    assert!(
        sim_scifi > 0.45,
        "Expected related sci-fi embeddings to have high cosine similarity, got {sim_scifi}"
    );
    assert!(
        sim_scifi > sim_unrelated + 0.25,
        "Expected sci-fi similarity ({sim_scifi}) >> unrelated cooking ({sim_unrelated})"
    );

    let batch = compute_batch_embeddings(&[
        EmbeddingInput {
            id: Some("1".to_owned()),
            title: "Interstellar".to_owned(),
            synopsis: None,
            genres: Some("Sci-Fi".to_owned()),
            category: None,
        },
        EmbeddingInput {
            id: Some("2".to_owned()),
            title: "The Godfather".to_owned(),
            synopsis: None,
            genres: Some("Crime, Drama".to_owned()),
            category: None,
        },
    ]);
    assert_eq!(batch.len(), 2);
    assert!(decode_embedding_b64(&batch[0]).is_some());
}

#[test]
fn test_dual_centroids_and_4_tower_mmr_feed_ranking() {
    let emb_action = compute_embedding(
        "John Wick",
        Some("Hitman action thriller"),
        Some("Action, Thriller"),
        Some("Movies"),
    );
    let emb_sequel = compute_embedding(
        "John Wick: Chapter 2",
        Some("Hitman returns for vengeance"),
        Some("Action, Thriller"),
        Some("Movies"),
    );
    let emb_horror = compute_embedding(
        "Haunted Asylum Ghost",
        Some("Terrifying paranormal horror"),
        Some("Horror"),
        Some("Movies"),
    );

    let history = vec![
        HistorySignal {
            id: "jw1".to_owned(),
            media_id: Some("jw1".to_owned()),
            title: "John Wick (2014)".to_owned(),
            embedding_b64: Some(emb_action.clone()),
            progress: 0.95,
            is_completed: true,
            is_favorite: true,
            days_ago: 1.0,
            ..HistorySignal::default()
        },
        // Abandoned horror movie (<5% progress on 2h movie -> negative vector)
        HistorySignal {
            id: "hor1".to_owned(),
            media_id: Some("hor1".to_owned()),
            title: "Haunted Asylum".to_owned(),
            embedding_b64: Some(emb_horror.clone()),
            progress: 0.02,
            position_ms: 120_000,
            duration_ms: 7_200_000,
            is_completed: false,
            days_ago: 1.0,
            ..HistorySignal::default()
        },
    ];

    let profile = build_dual_centroids(&history);
    assert!(profile.has_profile);
    assert_eq!(profile.negative_vectors.len(), 1);

    let candidates = vec![
        CandidateSignal {
            id: "c_horror".to_owned(),
            title: "Haunted Asylum 2".to_owned(),
            embedding_b64: Some(emb_horror.clone()),
            rating: Some(6.5),
            quality: Some("720p".to_owned()),
            year: Some("2020".to_owned()),
            genres: Some("Horror".to_owned()),
            ..CandidateSignal::default()
        },
        CandidateSignal {
            id: "c_sequel".to_owned(),
            title: "John Wick: Chapter 2 (2024)".to_owned(),
            embedding_b64: Some(emb_sequel.clone()),
            rating: Some(8.5),
            quality: Some("4K".to_owned()),
            year: Some("2024".to_owned()),
            genres: Some("Action".to_owned()),
            ..CandidateSignal::default()
        },
    ];

    let ranked = rank_composite_feed(&history, &candidates, 5, 0.65);
    assert_eq!(ranked.len(), 2);
    assert_eq!(
        ranked[0].id, "c_sequel",
        "Sequel matching positive cluster + franchise anchor must rank #1 above suppressed horror"
    );

    let related = find_related_items("jw1", &emb_action, &candidates, 2);
    assert_eq!(related.first().map(|c| c.id.as_str()), Some("c_sequel"));
}
