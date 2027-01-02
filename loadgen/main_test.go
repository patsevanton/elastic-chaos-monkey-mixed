package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestDocSize(t *testing.T) {
	for _, zone := range []string{"", "ru-central1-a"} {
		b := doc("id-1", time.Unix(0, 0).UTC(), zone)
		if len(b) != 2048 {
			t.Fatalf("zone=%q size %d", zone, len(b))
		}
	}
}

func TestBulkCounts(t *testing.T) {
	okBody := `{"errors":false,"items":[{"index":{"status":201}}]}`
	errHits := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.Contains(r.URL.Path, "_bulk") && errHits == 0 {
			errHits++
			http.Error(w, "no", 500)
			return
		}
		w.Write([]byte(okBody))
	}))
	defer srv.Close()

	if err := postBulk(srv.URL, doc("id-1", time.Unix(0, 0).UTC(), "")); err == nil {
		t.Fatal("expected bulk error")
	}
	if err := postBulk(srv.URL, doc("id-2", time.Unix(0, 0).UTC(), "")); err != nil {
		t.Fatal(err)
	}
}

func TestBulkBatchRetryAndPartial(t *testing.T) {
	var calls int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		n := atomic.AddInt32(&calls, 1)
		if n == 1 {
			http.Error(w, "no", 503)
			return
		}
		// Второй вызов: первый документ сохранён, второй получил 429.
		body := `{"errors":true,"items":[{"index":{"status":201}},{"index":{"status":429}}]}`
		if n >= 3 {
			body = `{"errors":false,"items":[{"index":{"status":201}}]}`
		}
		w.Write([]byte(body))
	}))
	defer srv.Close()

	beforeOK := testCounterValue(bulkOKC)
	docs := []docItem{
		{id: "a", body: doc("a", time.Unix(0, 0).UTC(), "")},
		{id: "b", body: doc("b", time.Unix(0, 0).UTC(), "")},
	}
	postBulkBatch(newHTTPClient(2*time.Second), srv.URL, docs, 2, time.Millisecond)
	if got := testCounterValue(bulkOKC) - beforeOK; got != 2 {
		t.Fatalf("bulk ok delta = %v, want 2", got)
	}
	if calls < 3 {
		t.Fatalf("calls = %d, want >= 3", calls)
	}
}

func TestSearchShardFailure(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Write([]byte(`{"timed_out":false,"_shards":{"total":3,"successful":2,"failed":1}}`))
	}))
	defer srv.Close()

	before := testCounterValue(searchErrC)
	q := searchQuery{name: "match_all", body: `{"size":1,"query":{"match_all":{}}}`}
	searchOnce(newHTTPClient(time.Second), srv.URL, q, 0, 0)
	if got := testCounterValue(searchErrC) - before; got != 1 {
		t.Fatalf("search err delta = %v, want 1", got)
	}
}

func TestSearchTimedOutBody(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Write([]byte(`{"timed_out":true,"_shards":{"total":1,"successful":1,"failed":0}}`))
	}))
	defer srv.Close()

	before := testCounterValue(searchErrC)
	q := searchQuery{name: "range", body: `{}`}
	searchOnce(newHTTPClient(time.Second), srv.URL, q, 0, 0)
	if got := testCounterValue(searchErrC) - before; got != 1 {
		t.Fatalf("search err delta = %v, want 1", got)
	}
}

func TestBulkBodyBatch(t *testing.T) {
	docs := []docItem{
		{id: "1", body: doc("1", time.Unix(0, 0).UTC(), "")},
		{id: "2", body: doc("2", time.Unix(0, 0).UTC(), "")},
	}
	body := buildBulkBody(docs)
	lines := strings.Split(strings.TrimSpace(string(body)), "\n")
	if len(lines) != 4 {
		t.Fatalf("lines = %d, want 4", len(lines))
	}
	var meta map[string]map[string]string
	if err := json.Unmarshal([]byte(lines[0]), &meta); err != nil {
		t.Fatal(err)
	}
	if meta["index"]["_id"] != "1" {
		t.Fatalf("meta = %v", fmt.Sprint(meta))
	}
}
