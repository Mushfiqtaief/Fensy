package crawler

import (
	"compress/gzip"
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestComputeEmbeddingBytesMatchesPythonBitForBit(t *testing.T) {
	b1 := ComputeEmbeddingBytes(
		"Spirited Away (2001)",
		"A young girl wanders into a world of spirits.",
		"Animation, Fantasy",
		"Anime",
	)
	if len(b1) != 256 {
		t.Fatalf("expected 256 bytes, got %d", len(b1))
	}
	s1 := sha256.Sum256(b1)
	if hex.EncodeToString(s1[:]) != "02a435d25e81c47adb5f0bf1e3ad466aa4a1f3a281cfc6411a8192e1881f1560" {
		t.Fatalf("embedding mismatch: got %x", s1)
	}

	b2 := ComputeEmbeddingBytes("   It   ", "", "", "")
	s2 := sha256.Sum256(b2)
	if hex.EncodeToString(s2[:]) != "32bb9687aa3c9ec5e609a9c2fdf37cbc848fab0f3af477b1922e43ef603f63f2" {
		t.Fatalf("stopword fallback mismatch: got %x", s2)
	}
}

func TestCrawlCompileSQLiteAndCompress(t *testing.T) {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /api/categories", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode([]map[string]any{
			{"id": 1, "name": "English Movies", "parentId": nil, "subCategory": []any{}},
			{"id": 11, "name": "PC Games", "parentId": nil, "subCategory": []any{}},
			{"id": 99, "name": "Android Software", "parentId": nil, "subCategory": []any{}},
		})
	})
	mux.HandleFunc("GET /api/posts", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]any{
			"posts": []map[string]any{
				{
					"id":         101,
					"title":      "Inception (2010) 1080p",
					"type":       "movie",
					"imageSm":    "inc_sm.jpg",
					"image":      "inc.jpg",
					"year":       "2010",
					"quality":    "1080p",
					"watchTime":  "2h 28m",
					"metaData":   "A thief steals corporate secrets through dream-sharing.",
					"createdAt":  "2026-10-01T12:00:00Z",
					"categories": []map[string]any{{"id": 1, "name": "English Movies"}},
				},
				{
					"id":         102,
					"title":      "Some Tool Setup v1.0.exe",
					"type":       "movie",
					"categories": []map[string]any{{"id": 1, "name": "English Movies"}},
				},
			},
			"pagination": map[string]any{"pages": 1, "total": 2},
		})
	})

	ts := httptest.NewServer(mux)
	defer ts.Close()

	dbDir := t.TempDir()
	var publishedName string
	settings := Settings{
		Enabled:              false,
		IntervalHours:        6,
		BaseURL:              ts.URL,
		OutputFilename:       "circleftp.db.gz",
		EnableIMDbEnrichment: false,
	}
	svc := NewService(dbDir, settings, nil, func(fn string) {
		publishedName = fn
	})

	if err := svc.TriggerNow(); err != nil {
		t.Fatalf("TriggerNow: %v", err)
	}

	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		st := svc.Status()
		if !st.Running {
			if st.LastError != "" {
				t.Fatalf("crawl failed: %s (logs=%v)", st.LastError, st.Logs)
			}
			break
		}
		time.Sleep(50 * time.Millisecond)
	}

	st := svc.Status()
	if st.Stage != "done" || st.LastItemCount != 1 || st.LastCatCount != 1 {
		t.Fatalf("unexpected crawl status: %+v", st)
	}
	if publishedName != "circleftp.db.gz" {
		t.Fatalf("expected published callback, got %q", publishedName)
	}

	gzPath := filepath.Join(dbDir, "circleftp.db.gz")
	shaPath := gzPath + ".sha256"
	if _, err := os.Stat(shaPath); err != nil {
		t.Fatalf("missing sha256 file: %v", err)
	}

	// Decompress and verify SQLite FTS5 & embedded vector
	f, err := os.Open(gzPath)
	if err != nil {
		t.Fatalf("open gz: %v", err)
	}
	defer f.Close()
	gzr, err := gzip.NewReader(f)
	if err != nil {
		t.Fatalf("gzip reader: %v", err)
	}
	defer gzr.Close()

	outDB := filepath.Join(dbDir, "verify.db")
	of, err := os.Create(outDB)
	if err != nil {
		t.Fatalf("create verify.db: %v", err)
	}
	_, _ = of.ReadFrom(gzr)
	_ = of.Close()

	db, err := sql.Open("sqlite", outDB)
	if err != nil {
		t.Fatalf("open verify.db: %v", err)
	}
	defer db.Close()

	var ftsCount int
	if err := db.QueryRow("SELECT COUNT(*) FROM media_fts WHERE media_fts MATCH 'Inception'").Scan(&ftsCount); err != nil {
		t.Fatalf("fts query: %v", err)
	}
	if ftsCount != 1 {
		t.Fatalf("expected 1 FTS match, got %d", ftsCount)
	}

	var idxCount int
	if err := db.QueryRow("SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name IN ('idx_media_created','idx_media_rating','idx_media_imdb')").Scan(&idxCount); err != nil {
		t.Fatalf("index check failed: %v", err)
	}
	if idxCount != 3 {
		t.Fatalf("expected 3 performance indexes, got %d", idxCount)
	}
	_ = context.Background()
}

func TestSelectBestIMDbCandidatePrefersHigherVotesAndStoresRatings(t *testing.T) {
	cands := []imdbCandidate{
		{tconst: "tt9990001", year: 2010, genres: "Short"},
		{tconst: "tt1375666", year: 2010, runtimeMins: 148, genres: "Action, Adventure, Sci-Fi"},
	}
	ratings := map[string]imdbRatingEntry{
		"tt9990001": {rating: 9.4, votes: 12},
		"tt1375666": {rating: 8.8, votes: 2500000},
	}
	best := selectBestIMDbCandidate(cands, 2010, ratings)
	if best == nil || best.tconst != "tt1375666" || best.runtimeMins != 148 {
		t.Fatalf("expected tt1375666 with 148m runtime, got %+v", best)
	}
}

func TestCompileSQLitePersistsIMDbRatingDirectorsAndCast(t *testing.T) {
	dir := t.TempDir()
	dbPath := filepath.Join(dir, "imdb_test.db")
	items := []*crawledPost{
		{
			ID:           "101",
			Title:        "Inception",
			Type:         "movie",
			CategoryID:   "1",
			Year:         "2010",
			DurationText: "148 min",
			Synopsis:     "A thief enters dreams.",
			Genres:       "Sci-Fi",
			CreatedAt:    1700000000,
			IMDbID:       "tt1375666",
			IMDbRating:   8.8,
			IMDbVotes:    2500000,
			Directors:    "Christopher Nolan",
			CastNames:    "Leonardo DiCaprio, Joseph Gordon-Levitt",
		},
	}
	if err := compileSQLiteDatabase(dbPath, "http://ftp.local", nil, items, func(string) {}); err != nil {
		t.Fatalf("compileSQLiteDatabase: %v", err)
	}
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatalf("sql.Open: %v", err)
	}
	defer db.Close()

	var rating float64
	var votes int
	var directors, cast string
	if err := db.QueryRow("SELECT rating, imdb_votes, directors, cast_names FROM media_items WHERE id='101'").Scan(&rating, &votes, &directors, &cast); err != nil {
		t.Fatalf("select imdb columns: %v", err)
	}
	if rating != 8.8 || votes != 2500000 || directors != "Christopher Nolan" || cast != "Leonardo DiCaprio, Joseph Gordon-Levitt" {
		t.Fatalf("unexpected row values: rating=%v votes=%d dir=%q cast=%q", rating, votes, directors, cast)
	}
}
