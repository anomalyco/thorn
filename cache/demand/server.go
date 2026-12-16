// Only reachable from the Durable Object. No publishing credentials in this VM.
package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

type record struct{ ID, Blob, Digest string }

type approval struct{ Spec, Plan string }

var allowed map[string]approval
var busy sync.Mutex

func valid(s string) bool {
	_, err := hex.DecodeString(s)
	return len(s) == 64 && err == nil
}

func build(w http.ResponseWriter, r *http.Request) {
	key := r.PathValue("key")
	job, ok := allowed[key]
	if !ok || !valid(key) {
		http.NotFound(w, r)
		return
	}
	if !busy.TryLock() {
		http.Error(w, "busy", 409)
		return
	}
	defer busy.Unlock()
	dir, err := os.MkdirTemp("/tmp", "job-")
	if err != nil {
		http.Error(w, "workspace", 500)
		return
	}
	defer os.RemoveAll(dir)
	ctx, cancel := context.WithTimeout(r.Context(), 12*time.Minute)
	defer cancel()
	plan := exec.CommandContext(ctx, "/thorn", "plan", job.Spec)
	plan.Env = []string{"HOME=/tmp", "THORN_HOME=/tmp/data", "THORN_CACHE=0"}
	plan.Stderr = os.Stderr
	raw, err := plan.Output()
	if err != nil || fmt.Sprintf("%x", sha256.Sum256(raw)) != job.Plan {
		http.Error(w, "plan mismatch", 422)
		return
	}
	cmd := exec.CommandContext(ctx, "/thorn", "pack", dir, job.Spec)
	cmd.Env = []string{"HOME=/tmp", "THORN_HOME=/tmp/data", "THORN_JOBS=2"}
	cmd.Stderr = os.Stderr
	out, err := cmd.Output()
	index := string(out)
	if len(index) > 0 && index[len(index)-1] == '\n' {
		index = index[:len(index)-1]
	}
	if err != nil || !valid(index) {
		http.Error(w, "build failed", 502)
		return
	}
	data, err := os.ReadFile(filepath.Join(dir, index+".json"))
	var pack struct {
		Version int
		Records []record
	}
	if err != nil || fmt.Sprintf("%x", sha256.Sum256(data)) != index || json.Unmarshal(data, &pack) != nil || pack.Version != 3 {
		http.Error(w, "bad pack", 500)
		return
	}
	for _, item := range pack.Records {
		if item.ID != key+"-"+strings.Split(job.Spec, "@")[0] || !valid(item.Blob) || !valid(item.Digest) {
			continue
		}
		f, err := os.Open(filepath.Join(dir, item.Blob+".tar.zst"))
		if err != nil {
			break
		}
		defer f.Close()
		info, err := f.Stat()
		if err != nil || info.Size() > 100000000 {
			http.Error(w, "oversize", 413)
			return
		}
		w.Header().Set("X-Thorn-Blob", item.Blob)
		w.Header().Set("X-Thorn-Tree", item.Digest)
		http.ServeContent(w, r, item.Blob+".tar.zst", time.Time{}, f)
		return
	}
	http.Error(w, "identity mismatch", 422)
}

func main() {
	data, err := os.ReadFile("/approved.json")
	if err != nil || json.Unmarshal(data, &allowed) != nil {
		log.Fatal("missing catalog")
	}
	http.HandleFunc("GET /ready", func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(204) })
	http.HandleFunc("POST /build/{key}", build)
	log.Fatal(http.ListenAndServe(":8080", nil))
}
