package main

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promhttp"
)

const (
	indexName     = "load"
	indexShards   = 1
	indexReplicas = 2
)

var (
	bulkOKC    = prometheus.NewCounter(prometheus.CounterOpts{Name: "loadgen_bulk_ok_total"})
	bulkErrC   = prometheus.NewCounter(prometheus.CounterOpts{Name: "loadgen_bulk_err_total"})
	searchOKC  = prometheus.NewCounter(prometheus.CounterOpts{Name: "loadgen_search_ok_total"})
	searchErrC = prometheus.NewCounter(prometheus.CounterOpts{Name: "loadgen_search_err_total"})
	bulkDurH   = prometheus.NewHistogram(prometheus.HistogramOpts{
		Name:    "loadgen_bulk_duration_seconds",
		Buckets: prometheus.DefBuckets,
	})
	searchDurH = prometheus.NewHistogram(prometheus.HistogramOpts{
		Name:    "loadgen_search_duration_seconds",
		Buckets: prometheus.DefBuckets,
	})
)

func doc(id string, ts time.Time, zone string) []byte {
	prefix, err := json.Marshal(map[string]string{
		"id":   id,
		"ts":   ts.UTC().Format(time.RFC3339),
		"zone": zone,
		"body": "",
	})
	if err != nil {
		panic(err)
	}
	// "body":"" is 8 bytes; pad inside the string to 2048.
	pad := 2048 - len(prefix)
	if pad < 0 {
		panic(fmt.Sprintf("fields exceed 2048: %d", len(prefix)))
	}
	out, err := json.Marshal(map[string]string{
		"id":   id,
		"ts":   ts.UTC().Format(time.RFC3339),
		"zone": zone,
		"body": string(bytes.Repeat([]byte("x"), pad)),
	})
	if err != nil {
		panic(err)
	}
	if len(out) != 2048 {
		panic(fmt.Sprintf("size %d", len(out)))
	}
	return out
}

func postBulk(es string, body []byte) error {
	start := time.Now()
	defer func() { bulkDurH.Observe(time.Since(start).Seconds()) }()
	var meta struct {
		ID string `json:"id"`
	}
	if err := json.Unmarshal(body, &meta); err != nil {
		bulkErrC.Inc()
		return err
	}
	var buf bytes.Buffer
	fmt.Fprintf(&buf, `{"index":{"_index":"%s","_id":"%s"}}`+"\n", indexName, meta.ID)
	buf.Write(body)
	buf.WriteByte('\n')
	resp, err := http.Post(es+"/"+indexName+"/_bulk", "application/x-ndjson", &buf)
	if err != nil {
		bulkErrC.Inc()
		return err
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(resp.Body)
	if resp.StatusCode >= 300 {
		bulkErrC.Inc()
		return fmt.Errorf("bulk %d", resp.StatusCode)
	}
	var parsed struct {
		Errors bool `json:"errors"`
		Items  []struct {
			Index struct {
				Status int    `json:"status"`
				Result string `json:"result"`
			} `json:"index"`
		} `json:"items"`
	}
	if err := json.Unmarshal(raw, &parsed); err != nil || parsed.Errors || len(parsed.Items) != 1 || parsed.Items[0].Index.Status >= 300 {
		bulkErrC.Inc()
		return fmt.Errorf("bulk item")
	}
	bulkOKC.Inc()
	fmt.Printf("id %s\n", meta.ID)
	return nil
}

func stringsReader(s string) *bytes.Reader { return bytes.NewReader([]byte(s)) }

func main() {
	es := flag.String("es", os.Getenv("ES_URL"), "elasticsearch url")
	flag.Parse()
	if *es == "" {
		fmt.Fprintln(os.Stderr, "ES_URL")
		os.Exit(1)
	}
	prometheus.MustRegister(bulkOKC, bulkErrC, searchOKC, searchErrC, bulkDurH, searchDurH)
	go http.ListenAndServe(":8080", promhttp.Handler())
	ensureIndex(*es)
	go searchLoop(*es)
	bulkLoop(*es)
}

func ensureIndex(es string) {
	create := fmt.Sprintf(`{"settings":{"number_of_shards":%d,"number_of_replicas":%d}}`, indexShards, indexReplicas)
	for {
		req, _ := http.NewRequest(http.MethodPut, es+"/"+indexName, stringsReader(create))
		req.Header.Set("Content-Type", "application/json")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			fmt.Fprintf(os.Stderr, "ensureIndex: %v, retry\n", err)
			time.Sleep(2 * time.Second)
			continue
		}
		code := resp.StatusCode
		resp.Body.Close()
		if code == http.StatusOK || code == http.StatusCreated {
			return
		}
		if code == http.StatusBadRequest {
			// resource_already_exists_exception: индекс уже существует.
			// Логируем и доводим число реплик до indexReplicas, см. docs/agents/deploy.md.
			fmt.Fprintf(os.Stderr, "ensureIndex: %s already exists (http %d), ensuring replicas\n", indexName, code)
			if ensureReplicas(es) {
				return
			}
			continue
		}
		fmt.Fprintf(os.Stderr, "ensureIndex: PUT %s => http %d, retry\n", indexName, code)
		time.Sleep(2 * time.Second)
	}
}

func ensureReplicas(es string) bool {
	body := fmt.Sprintf(`{"index":{"number_of_replicas":%d}}`, indexReplicas)
	req, _ := http.NewRequest(http.MethodPut, es+"/"+indexName+"/_settings", stringsReader(body))
	req.Header.Set("Content-Type", "application/json")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		fmt.Fprintf(os.Stderr, "ensureReplicas: %v\n", err)
		return false
	}
	code := resp.StatusCode
	resp.Body.Close()
	if code >= 200 && code < 300 {
		return true
	}
	fmt.Fprintf(os.Stderr, "ensureReplicas: http %d\n", code)
	return false
}

func bulkLoop(es string) {
	for i := 0; ; i++ {
		id := fmt.Sprintf("%d-%d", time.Now().UnixNano(), i)
		// zone пустая: под не знает свою зону, downward API и env ZONE нет.
		// Паддинг body считается от этой пустой строки, размер документа остаётся 2048.
		_ = postBulk(es, doc(id, time.Now(), ""))
	}
}

func searchLoop(es string) {
	for {
		start := time.Now()
		resp, err := http.Post(es+"/"+indexName+"/_search", "application/json", stringsReader(`{"size":1,"query":{"match_all":{}}}`))
		searchDurH.Observe(time.Since(start).Seconds())
		if err != nil || resp.StatusCode >= 300 {
			searchErrC.Inc()
		} else {
			searchOKC.Inc()
		}
		if resp != nil {
			resp.Body.Close()
		}
	}
}
