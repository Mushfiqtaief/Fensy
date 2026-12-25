package crawler

import (
	"crypto/md5"
	"encoding/binary"
	"math"
	"regexp"
	"strings"
)

var stopwords = map[string]struct{}{
	"the": {}, "and": {}, "for": {}, "with": {}, "from": {}, "that": {}, "this": {}, "into": {},
	"over": {}, "under": {}, "after": {}, "before": {}, "about": {}, "when": {}, "where": {}, "while": {},
	"your": {}, "their": {}, "have": {}, "will": {}, "are": {}, "was": {}, "were": {}, "been": {},
	"being": {}, "has": {}, "had": {}, "but": {}, "not": {}, "you": {}, "all": {}, "any": {},
	"can": {}, "her": {}, "his": {}, "its": {}, "our": {}, "out": {}, "who": {}, "what": {},
	"which": {}, "how": {}, "why": {},
}

var wordSplitRe = regexp.MustCompile(`[^a-zA-Z0-9]+`)

const (
	f32_07 = float32(0.7)
	f32_06 = float32(0.6)
)

func hashFeatureInto(vec *[64]float32, feature string, weight float32) {
	digest := md5.Sum([]byte(feature))
	b1 := binary.LittleEndian.Uint32(digest[0:4]) % 64
	s1 := float32(1.0)
	if (digest[4] & 1) != 0 {
		s1 = -1.0
	}
	b2 := binary.LittleEndian.Uint32(digest[8:12]) % 64
	s2 := float32(1.0)
	if (digest[12] & 1) != 0 {
		s2 = -1.0
	}
	vec[b1] += s1 * weight
	vec[b2] += s2 * (weight * f32_07)
}

func tokenizeAndAccumulate(vec *[64]float32, text string, weight, bigramWeight float32) {
	if text == "" {
		return
	}
	parts := wordSplitRe.Split(strings.ToLower(text), -1)
	tokens := make([]string, 0, len(parts))
	for _, p := range parts {
		if len(p) >= 2 {
			if _, isStop := stopwords[p]; !isStop {
				tokens = append(tokens, p)
			}
		}
	}
	for _, tok := range tokens {
		hashFeatureInto(vec, tok, weight)
		if len(tok) >= 5 {
			hashFeatureInto(vec, "stem:"+tok[:4], weight*f32_06)
		}
	}
	for i := 0; i < len(tokens)-1; i++ {
		hashFeatureInto(vec, "bi:"+tokens[i]+"_"+tokens[i+1], bigramWeight)
	}
}

// ComputeEmbeddingBytes computes a deterministic L2-normalized 64-dim float32
// vector encoded as a 256-byte little-endian BLOB, bit-for-bit aligned with
// tools/indexer/hash_embeddings.py and core/fensy_engine/src/catalog/ml.rs.
func ComputeEmbeddingBytes(title, synopsis, genres, category string) []byte {
	var vec [64]float32
	tokenizeAndAccumulate(&vec, title, 3.0, 2.0)
	if genres != "" {
		tokenizeAndAccumulate(&vec, genres, 2.5, 2.0)
	}
	if category != "" {
		tokenizeAndAccumulate(&vec, category, 2.0, 2.0)
	}
	if synopsis != "" {
		tokenizeAndAccumulate(&vec, synopsis, 1.0, 2.0)
	}

	var normSq float64
	for _, x := range vec {
		fx := float64(x)
		normSq += fx * fx
	}
	if normSq <= 0.0 && strings.TrimSpace(title) != "" {
		hashFeatureInto(&vec, strings.ToLower(strings.TrimSpace(title)), 1.0)
		normSq = 0.0
		for _, x := range vec {
			fx := float64(x)
			normSq += fx * fx
		}
	}

	if normSq > 0.0 {
		norm := math.Sqrt(normSq)
		for i, x := range vec {
			vec[i] = float32(float64(x) / norm)
		}
	}

	out := make([]byte, 256)
	for i, x := range vec {
		binary.LittleEndian.PutUint32(out[i*4:(i+1)*4], math.Float32bits(x))
	}
	return out
}
