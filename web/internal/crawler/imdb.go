package crawler

import (
	"bufio"
	"compress/gzip"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"
)

const (
	imdbBasicsURL     = "https://datasets.imdbws.com/title.basics.tsv.gz"
	imdbRatingsURL    = "https://datasets.imdbws.com/title.ratings.tsv.gz"
	cinemetaBaseURL   = "https://v3-cinemeta.strem.io/meta"
	imdbCacheMaxAge   = 12 * time.Hour
	imdbMinFileBytes  = 50_000_000
	ratingsMinBytes   = 2_000_000
	imdbMaxFileBytes  = 512 << 20 // 512 MB cap
	cinemetaBatchMax  = 150
	cinemetaWorkers   = 4
	cinemetaTimeout   = 25 * time.Second
	cinemetaCacheFile = ".cinemeta_cache.json"
)

var (
	imdbYearRe     = regexp.MustCompile(`\b(19\d\d|20\d\d)\b`)
	imdbNoiseRe    = regexp.MustCompile(`(?i)\b(1080p|720p|480p|360p|2160p|4k|uhd|bluray|bdrip|brrip|web-?dl|webrip|hdrip|hdtv|dvdrip|remux|x264|x265|hevc|h264|h265|10bit|aac|ddp?5\.1|atmos|esub|msub|dual audio|multi audio|hindi|bengali|tamil|telugu|kannada|malayalam|english|dubbed|subbed|cam|hdcam|predvd|rip|remastered|extended|directors cut)\b`)
	imdbSeasonRe   = regexp.MustCompile(`(?i)\b(season\s*\d+|s\d+(-s?\d+)?|all\s*seasons?|complete\s*series|part\s*\d+|vol(ume)?\.?\s*\d+)\b`)
	imdbBracketRe  = regexp.MustCompile(`\[(.*?)\]|\((.*?)\)`)
	imdbNonAlnumRe = regexp.MustCompile(`[^a-z0-9]+`)
)

func asciiLower(s string) string {
	var b strings.Builder
	b.Grow(len(s))
	for _, r := range s {
		if r < 128 {
			if r >= 'A' && r <= 'Z' {
				b.WriteByte(byte(r + ('a' - 'A')))
			} else {
				b.WriteByte(byte(r))
			}
		} else if unicode.IsLetter(r) || unicode.IsDigit(r) {
			// Skip non-ASCII diacritics just as NFKD->ascii ignore drops accents.
		}
	}
	return b.String()
}

func normalizeIMDbTitle(title string) string {
	s := strings.ReplaceAll(asciiLower(title), "&", " and ")
	return strings.TrimSpace(imdbNonAlnumRe.ReplaceAllString(s, " "))
}

func normalizeMediaTitle(title string) string {
	s := asciiLower(title)
	s = imdbBracketRe.ReplaceAllStringFunc(s, func(match string) string {
		inner := ""
		if len(match) >= 2 {
			inner = match[1 : len(match)-1]
		}
		if imdbNoiseRe.MatchString(inner) || imdbYearRe.MatchString(inner) {
			return " "
		}
		return match
	})
	s = imdbNoiseRe.ReplaceAllString(s, " ")
	s = imdbSeasonRe.ReplaceAllString(s, " ")
	s = strings.ReplaceAll(s, "&", " and ")
	return strings.TrimSpace(imdbNonAlnumRe.ReplaceAllString(s, " "))
}

func extractYear(rawYear, title string) int {
	for _, src := range []string{rawYear, title} {
		if m := imdbYearRe.FindString(src); m != "" {
			if y, err := strconv.Atoi(m); err == nil {
				return y
			}
		}
	}
	return 0
}

type imdbKey struct {
	normTitle string
	isSeries  bool
}

type imdbCandidate struct {
	year        int
	runtimeMins int
	tconst      string
	genres      string
}

type imdbRatingEntry struct {
	rating float64
	votes  int
}

func downloadCachedGzipDataset(
	ctx context.Context,
	urlStr string,
	cacheFilename string,
	minBytes int64,
	label string,
	logFn func(string),
) (string, error) {
	cachePath := filepath.Join(os.TempDir(), cacheFilename)
	if info, err := os.Stat(cachePath); err == nil && !info.IsDir() {
		if time.Since(info.ModTime()) < imdbCacheMaxAge && info.Size() >= minBytes {
			logFn(fmt.Sprintf("[IMDb] Reusing cached %s (%d MB)", label, info.Size()/(1024*1024)))
			return cachePath, nil
		}
	}

	logFn(fmt.Sprintf("[IMDb] Downloading public IMDb %s...", label))
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, urlStr, nil)
	if err != nil {
		return "", err
	}
	req.Header.Set("User-Agent", "FensyIndexer/2.2")

	client := &http.Client{Timeout: 3 * time.Minute}
	resp, err := client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("HTTP %d downloading %s", resp.StatusCode, label)
	}

	tmpPath := cachePath + ".tmp"
	f, err := os.OpenFile(tmpPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
	if err != nil {
		return "", err
	}
	written, copyErr := io.Copy(f, io.LimitReader(resp.Body, imdbMaxFileBytes))
	closeErr := f.Close()
	if copyErr != nil || closeErr != nil || written == 0 {
		_ = os.Remove(tmpPath)
		if copyErr != nil {
			return "", copyErr
		}
		if closeErr != nil {
			return "", closeErr
		}
		return "", fmt.Errorf("empty %s dataset", label)
	}
	if err := os.Rename(tmpPath, cachePath); err != nil {
		_ = os.Remove(tmpPath)
		return "", err
	}
	logFn(fmt.Sprintf("[IMDb] Downloaded %s (%d MB)", label, written/(1024*1024)))
	return cachePath, nil
}

func loadIMDbRatingsForConsts(
	ctx context.Context,
	needed map[string]struct{},
	logFn func(string),
) map[string]imdbRatingEntry {
	out := make(map[string]imdbRatingEntry, len(needed))
	if len(needed) == 0 {
		return out
	}
	gzPath, err := downloadCachedGzipDataset(
		ctx,
		imdbRatingsURL,
		"fensy_imdb_ratings.tsv.gz",
		ratingsMinBytes,
		"title.ratings.tsv.gz",
		logFn,
	)
	if err != nil {
		logFn(fmt.Sprintf("[IMDb] Warning: skipped ratings dataset (%v)", err))
		return out
	}

	f, err := os.Open(gzPath)
	if err != nil {
		return out
	}
	defer f.Close()

	gz, err := gzip.NewReader(f)
	if err != nil {
		return out
	}
	defer gz.Close()

	reader := bufio.NewReaderSize(gz, 256*1024)
	_, _ = reader.ReadString('\n') // header: tconst averageRating numVotes
	for {
		line, readErr := reader.ReadString('\n')
		if len(line) > 0 {
			line = strings.TrimRight(line, "\r\n")
			parts := strings.Split(line, "\t")
			if len(parts) >= 3 {
				tc := parts[0]
				if _, ok := needed[tc]; ok {
					avg, _ := strconv.ParseFloat(parts[1], 64)
					votes, _ := strconv.Atoi(parts[2])
					out[tc] = imdbRatingEntry{rating: avg, votes: votes}
				}
			}
		}
		if readErr != nil {
			break
		}
	}
	return out
}

func selectBestIMDbCandidate(
	cands []imdbCandidate,
	targetYear int,
	ratings map[string]imdbRatingEntry,
) *imdbCandidate {
	if len(cands) == 0 {
		return nil
	}

	pool := cands
	if targetYear > 0 {
		var exact []imdbCandidate
		for _, c := range cands {
			if c.year == targetYear {
				exact = append(exact, c)
			}
		}
		if len(exact) == 0 {
			for _, c := range cands {
				if c.year > 0 && absInt(c.year-targetYear) <= 1 {
					exact = append(exact, c)
				}
			}
		}
		if len(exact) > 0 {
			pool = exact
		}
	}

	best := &pool[0]
	bestRating := ratings[best.tconst]
	for i := 1; i < len(pool); i++ {
		c := &pool[i]
		r := ratings[c.tconst]
		// Prefer higher vote count (filters out obscure namesake shorts/episodes)
		if r.votes != bestRating.votes {
			if r.votes > bestRating.votes {
				best = c
				bestRating = r
			}
			continue
		}
		if r.rating > bestRating.rating {
			best = c
			bestRating = r
			continue
		}
		if (best.genres == "" && c.genres != "") || (best.year == 0 && c.year > 0) {
			best = c
			bestRating = r
		}
	}
	return best
}

func enrichItemsWithIMDb(ctx context.Context, items []*crawledPost, logFn func(string)) int {
	if len(items) == 0 {
		return 0
	}

	type parsedMeta struct {
		item     *crawledPost
		norm     string
		year     int
		isSeries bool
	}
	needed := make(map[string]struct{}, len(items))
	parsed := make([]parsedMeta, 0, len(items))
	for _, it := range items {
		norm := normalizeMediaTitle(it.Title)
		if len(norm) >= 2 {
			needed[norm] = struct{}{}
			parsed = append(parsed, parsedMeta{
				item:     it,
				norm:     norm,
				year:     extractYear(it.Year, it.Title),
				isSeries: strings.EqualFold(it.Type, "series"),
			})
		}
	}

	gzPath, err := downloadCachedGzipDataset(
		ctx,
		imdbBasicsURL,
		"fensy_imdb_basics.tsv.gz",
		imdbMinFileBytes,
		"title.basics.tsv.gz",
		logFn,
	)
	if err != nil {
		logFn(fmt.Sprintf("[IMDb] Warning: skipped dataset enrichment (%v)", err))
		return 0
	}

	f, err := os.Open(gzPath)
	if err != nil {
		logFn(fmt.Sprintf("[IMDb] Warning: could not open cached dataset (%v)", err))
		return 0
	}
	defer f.Close()

	gz, err := gzip.NewReader(f)
	if err != nil {
		logFn(fmt.Sprintf("[IMDb] Warning: gzip decode error (%v)", err))
		return 0
	}
	defer gz.Close()

	started := time.Now()
	lookup := make(map[imdbKey][]imdbCandidate, len(needed)/2)
	matchedConsts := make(map[string]struct{}, len(items))
	reader := bufio.NewReaderSize(gz, 256*1024)
	_, _ = reader.ReadString('\n')

	for {
		line, readErr := reader.ReadString('\n')
		if len(line) > 0 {
			line = strings.TrimRight(line, "\r\n")
			parts := strings.Split(line, "\t")
			if len(parts) >= 9 {
				tType := parts[1]
				var isSeries bool
				validType := true
				switch tType {
				case "movie", "tvMovie":
					isSeries = false
				case "tvSeries", "tvMiniSeries":
					isSeries = true
				default:
					validType = false
				}
				if validType {
					pNorm := normalizeIMDbTitle(parts[2])
					oNorm := ""
					if parts[3] != parts[2] {
						oNorm = normalizeIMDbTitle(parts[3])
					}
					_, pMatch := needed[pNorm]
					oMatch := false
					if oNorm != "" {
						_, oMatch = needed[oNorm]
					}
					if pMatch || oMatch {
						startYear := 0
						if y, yErr := strconv.Atoi(parts[5]); yErr == nil {
							startYear = y
						}
						runtimeMins := 0
						if rt, rtErr := strconv.Atoi(parts[7]); rtErr == nil && rt > 0 {
							runtimeMins = rt
						}
						genres := ""
						if parts[8] != `\N` {
							genres = strings.ReplaceAll(parts[8], ",", ", ")
						}
						cand := imdbCandidate{
							year:        startYear,
							runtimeMins: runtimeMins,
							tconst:      parts[0],
							genres:      genres,
						}
						matchedConsts[parts[0]] = struct{}{}
						if pMatch {
							k := imdbKey{normTitle: pNorm, isSeries: isSeries}
							lookup[k] = append(lookup[k], cand)
						}
						if oMatch {
							k := imdbKey{normTitle: oNorm, isSeries: isSeries}
							lookup[k] = append(lookup[k], cand)
						}
					}
				}
			}
		}
		if readErr != nil {
			break
		}
	}

	ratings := loadIMDbRatingsForConsts(ctx, matchedConsts, logFn)

	matched := 0
	rated := 0
	for _, pm := range parsed {
		cands := lookup[imdbKey{normTitle: pm.norm, isSeries: pm.isSeries}]
		best := selectBestIMDbCandidate(cands, pm.year, ratings)
		if best != nil {
			pm.item.IMDbID = best.tconst
			if best.genres != "" {
				pm.item.IMDbGenres = best.genres
			}
			if best.year > 0 && strings.TrimSpace(pm.item.Year) == "" {
				pm.item.Year = strconv.Itoa(best.year)
			}
			if best.runtimeMins > 0 && strings.TrimSpace(pm.item.DurationText) == "" {
				pm.item.DurationText = fmt.Sprintf("%d min", best.runtimeMins)
			}
			if r, ok := ratings[best.tconst]; ok && r.rating > 0 {
				pm.item.IMDbRating = r.rating
				pm.item.IMDbVotes = r.votes
				rated++
			}
			matched++
		}
	}

	logFn(fmt.Sprintf("[IMDb] Matched %d/%d items (%d rated) in %.1fs", matched, len(items), rated, time.Since(started).Seconds()))
	return matched
}

type cinemetaCacheEntry struct {
	Rating    float64 `json:"rating,omitempty"`
	Genres    string  `json:"genres,omitempty"`
	Synopsis  string  `json:"synopsis,omitempty"`
	Directors string  `json:"directors,omitempty"`
	Cast      string  `json:"cast,omitempty"`
	FetchedAt int64   `json:"fetched_at"`
}

func applyCinemetaEntry(it *crawledPost, entry cinemetaCacheEntry) {
	if entry.Rating > 0 && it.IMDbRating <= 0 {
		it.IMDbRating = entry.Rating
	}
	if entry.Genres != "" && it.IMDbGenres == "" {
		it.IMDbGenres = entry.Genres
	}
	if entry.Synopsis != "" && strings.TrimSpace(it.Synopsis) == "" {
		it.Synopsis = entry.Synopsis
	}
	if entry.Directors != "" {
		it.Directors = entry.Directors
	}
	if entry.Cast != "" {
		it.CastNames = entry.Cast
	}
}

func loadCinemetaCache(cachePath string) map[string]cinemetaCacheEntry {
	out := make(map[string]cinemetaCacheEntry)
	data, err := os.ReadFile(cachePath)
	if err != nil {
		return out
	}
	_ = json.Unmarshal(data, &out)
	return out
}

func saveCinemetaCache(cachePath string, cache map[string]cinemetaCacheEntry) {
	data, err := json.Marshal(cache)
	if err != nil {
		return
	}
	tmp := cachePath + ".tmp"
	if os.WriteFile(tmp, data, 0o644) == nil {
		_ = os.Rename(tmp, cachePath)
	}
}

// enrichTopItemsWithCinemeta mirrors the app's Cinemeta metadata resolver on
// the VPS so newest/popular items ship pre-enriched with cast, directors, synopsis,
// and ratings directly inside the offline SQLite database.
func enrichTopItemsWithCinemeta(
	ctx context.Context,
	dbDir string,
	items []*crawledPost,
	logFn func(string),
) int {
	if len(items) == 0 || dbDir == "" {
		return 0
	}
	cachePath := filepath.Join(dbDir, cinemetaCacheFile)
	cache := loadCinemetaCache(cachePath)

	// 1. Apply existing disk cache to all items first (instant)
	uncached := make([]*crawledPost, 0, cinemetaBatchMax)
	seenUncached := make(map[string]struct{}, cinemetaBatchMax)
	applied := 0
	for _, it := range items {
		if it.IMDbID == "" || !strings.HasPrefix(it.IMDbID, "tt") {
			continue
		}
		if c, ok := cache[it.IMDbID]; ok {
			applyCinemetaEntry(it, c)
			applied++
			continue
		}
		if _, dup := seenUncached[it.IMDbID]; !dup {
			seenUncached[it.IMDbID] = struct{}{}
			uncached = append(uncached, it)
		}
	}

	// Prioritize highest-rated / newest uncached entries up to cinemetaBatchMax
	sort.SliceStable(uncached, func(i, j int) bool {
		if uncached[i].IMDbVotes != uncached[j].IMDbVotes {
			return uncached[i].IMDbVotes > uncached[j].IMDbVotes
		}
		return uncached[i].NumID > uncached[j].NumID
	})
	if len(uncached) > cinemetaBatchMax {
		uncached = uncached[:cinemetaBatchMax]
	}

	if len(uncached) == 0 {
		if applied > 0 {
			logFn(fmt.Sprintf("[IMDb/Cinemeta] Applied cached cast/synopsis for %d items", applied))
		}
		return applied
	}

	fetchCtx, cancel := context.WithTimeout(ctx, cinemetaTimeout)
	defer cancel()

	client := &http.Client{Timeout: 5 * time.Second}
	workCh := make(chan *crawledPost, len(uncached))
	for _, it := range uncached {
		workCh <- it
	}
	close(workCh)

	var (
		mu      sync.Mutex
		wg      sync.WaitGroup
		fetched int
	)

	for w := 0; w < cinemetaWorkers; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for it := range workCh {
				if fetchCtx.Err() != nil {
					return
				}
				mediaType := "movie"
				if strings.EqualFold(it.Type, "series") {
					mediaType = "series"
				}
				u := fmt.Sprintf("%s/%s/%s.json", cinemetaBaseURL, mediaType, it.IMDbID)
				req, err := http.NewRequestWithContext(fetchCtx, http.MethodGet, u, nil)
				if err != nil {
					continue
				}
				req.Header.Set("User-Agent", "FensyIndexer/2.2")
				resp, err := client.Do(req)
				if err != nil {
					continue
				}
				var payload struct {
					Meta struct {
						IMDbRating  any      `json:"imdbRating"`
						Genres      []string `json:"genres"`
						Director    []string `json:"director"`
						Cast        []string `json:"cast"`
						Description string   `json:"description"`
					} `json:"meta"`
				}
				decErr := json.NewDecoder(resp.Body).Decode(&payload)
				_ = resp.Body.Close()
				if resp.StatusCode != http.StatusOK || decErr != nil {
					continue
				}

				ratingVal := 0.0
				switch v := payload.Meta.IMDbRating.(type) {
				case float64:
					ratingVal = v
				case string:
					ratingVal, _ = strconv.ParseFloat(strings.TrimSpace(v), 64)
				}
				entry := cinemetaCacheEntry{
					Rating:    ratingVal,
					Genres:    strings.Join(payload.Meta.Genres, ", "),
					Synopsis:  strings.TrimSpace(payload.Meta.Description),
					Directors: strings.Join(payload.Meta.Director, ", "),
					Cast:      strings.Join(payload.Meta.Cast, ", "),
					FetchedAt: time.Now().UTC().Unix(),
				}
				mu.Lock()
				cache[it.IMDbID] = entry
				applyCinemetaEntry(it, entry)
				fetched++
				applied++
				mu.Unlock()
			}
		}()
	}
	wg.Wait()

	if fetched > 0 {
		saveCinemetaCache(cachePath, cache)
	}
	logFn(fmt.Sprintf("[IMDb/Cinemeta] Enriched %d items (%d newly fetched)", applied, fetched))
	return applied
}

func absInt(x int) int {
	if x < 0 {
		return -x
	}
	return x
}
