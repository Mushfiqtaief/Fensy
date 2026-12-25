package api

import (
	"compress/gzip"
	"net/http"
	"strings"
	"sync"
)

var gzipWriterPool = sync.Pool{
	New: func() any {
		w, _ := gzip.NewWriterLevel(nil, gzip.DefaultCompression)
		return w
	},
}

type gzipResponseWriter struct {
	http.ResponseWriter
	gz          *gzip.Writer
	wroteHeader bool
	bypass      bool
}

func (g *gzipResponseWriter) WriteHeader(code int) {
	if g.wroteHeader {
		return
	}
	g.wroteHeader = true
	if code == http.StatusNoContent || code == http.StatusNotModified || g.Header().Get("Content-Encoding") != "" {
		g.bypass = true
		g.ResponseWriter.WriteHeader(code)
		return
	}
	g.Header().Del("Content-Length")
	g.Header().Set("Content-Encoding", "gzip")
	g.ResponseWriter.WriteHeader(code)
}

func (g *gzipResponseWriter) Write(p []byte) (int, error) {
	if !g.wroteHeader {
		g.WriteHeader(http.StatusOK)
	}
	if g.bypass {
		return g.ResponseWriter.Write(p)
	}
	return g.gz.Write(p)
}

func (g *gzipResponseWriter) Flush() {
	if !g.bypass && g.wroteHeader {
		_ = g.gz.Flush()
	}
	if f, ok := g.ResponseWriter.(http.Flusher); ok {
		f.Flush()
	}
}

func shouldGzipRequest(r *http.Request) bool {
	if r.Method == http.MethodHead {
		return false
	}
	if !strings.Contains(r.Header.Get("Accept-Encoding"), "gzip") {
		return false
	}
	p := r.URL.Path
	if p == "/api/admin/events" || strings.HasPrefix(p, "/api/app/db/") || strings.HasSuffix(p, ".woff2") {
		return false
	}
	return true
}

func (s *Server) serveWithGzip(w http.ResponseWriter, r *http.Request, next http.Handler) {
	if !shouldGzipRequest(r) {
		next.ServeHTTP(w, r)
		return
	}
	gz := gzipWriterPool.Get().(*gzip.Writer)
	gz.Reset(w)
	grw := &gzipResponseWriter{ResponseWriter: w, gz: gz}
	defer func() {
		if grw.wroteHeader && !grw.bypass {
			_ = gz.Close()
		}
		gz.Reset(nil)
		gzipWriterPool.Put(gz)
	}()
	next.ServeHTTP(grw, r)
}
