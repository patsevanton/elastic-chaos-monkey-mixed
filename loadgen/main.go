package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promhttp"
	dto "github.com/prometheus/client_model/go"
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
	bulkErrorsC = prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "loadgen_bulk_errors_total",
		Help: "Ошибки bulk-попыток по причине (timeout, http_429, http_5xx, network, other).",
	}, []string{"reason"})
	searchErrorsC = prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "loadgen_search_errors_total",
		Help: "Ошибки search-попыток по типу запроса и причине.",
	}, []string{"query", "reason"})
	bulkRetriesC = prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "loadgen_bulk_retries_total",
		Help: "Повторы bulk-запросов по причине.",
	}, []string{"reason"})
	searchRetriesC = prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "loadgen_search_retries_total",
		Help: "Повторы search-запросов по типу и причине.",
	}, []string{"query", "reason"})
	bulkAmbiguousC = prometheus.NewCounter(prometheus.CounterOpts{
		Name: "loadgen_bulk_ambiguous_total",
		Help: "Документы в bulk-попытках с неоднозначным исходом (таймаут/обрыв после отправки).",
	})
	searchShardsFailedC = prometheus.NewCounter(prometheus.CounterOpts{
		Name: "loadgen_search_shards_failed_total",
		Help: "Суммарное число failed-шардов в ответах поиска.",
	})
	searchTimedOutC = prometheus.NewCounter(prometheus.CounterOpts{
		Name: "loadgen_search_timed_out_total",
		Help: "Ответы поиска с timed_out=true.",
	})
	bulkBatchGauge = prometheus.NewGauge(prometheus.GaugeOpts{
		Name: "loadgen_bulk_batch_size",
		Help: "Размер bulk-пачки документов.",
	})
	configGauge = prometheus.NewGaugeVec(prometheus.GaugeOpts{
		Name: "loadgen_config_info",
		Help: "Конфигурация клиента (значение всегда 1).",
	}, []string{"bulk_batch", "bulk_retries", "search_retries", "timeout", "zone", "index_shards", "index_replicas"})
)

type config struct {
	es            string
	bulkBatch     int
	bulkRetries   int
	searchRetries int
	timeout       time.Duration
	backoff       time.Duration
	node          string
	pod           string
	zone          string
	indexShards   int
	indexReplicas int
}

type docItem struct {
	id   string
	body []byte
}

type bulkItemResult struct {
	status int
	reason string
}

type bulkResponse struct {
	Errors bool `json:"errors"`
	Items  []struct {
		Index struct {
			Status int    `json:"status"`
			Result string `json:"result"`
		} `json:"index"`
	} `json:"items"`
}

type searchQuery struct {
	name string
	body string
}

type searchResponse struct {
	TimedOut bool `json:"timed_out"`
	Shards   struct {
		Total      int `json:"total"`
		Successful int `json:"successful"`
		Failed     int `json:"failed"`
	} `json:"_shards"`
}

var (
	seq           uint64
	currentConfig config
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

func envInt(name string, def int) int {
	v := os.Getenv(name)
	if v == "" {
		return def
	}
	var n int
	if _, err := fmt.Sscanf(v, "%d", &n); err != nil {
		return def
	}
	return n
}

func envDuration(name string, def time.Duration) time.Duration {
	v := os.Getenv(name)
	if v == "" {
		return def
	}
	d, err := time.ParseDuration(v)
	if err != nil {
		return def
	}
	return d
}

func newHTTPClient(timeout time.Duration) *http.Client {
	transport := &http.Transport{
		Proxy: http.ProxyFromEnvironment,
		DialContext: (&net.Dialer{
			Timeout:   3 * time.Second,
			KeepAlive: 30 * time.Second,
		}).DialContext,
		MaxIdleConns:        256,
		MaxIdleConnsPerHost: 64,
		IdleConnTimeout:     90 * time.Second,
		TLSHandshakeTimeout: 5 * time.Second,
	}
	return &http.Client{Timeout: timeout, Transport: transport}
}

func nextID() string {
	n := atomic.AddUint64(&seq, 1)
	prefix := currentConfig.pod
	if prefix == "" {
		prefix = "loadgen"
	}
	return fmt.Sprintf("%s-%d-%d", prefix, time.Now().UnixNano(), n)
}

func logID(id string) {
	fmt.Printf("id %s zone=%s node=%s pod=%s\n", id, currentConfig.zone, currentConfig.node, currentConfig.pod)
}

func logAmbiguous(ids []string, reason string) {
	for _, id := range ids {
		fmt.Printf("ambiguous %s reason=%s zone=%s node=%s pod=%s\n", id, reason, currentConfig.zone, currentConfig.node, currentConfig.pod)
	}
}

func logErr(id, reason string) {
	fmt.Printf("err %s reason=%s zone=%s node=%s pod=%s\n", id, reason, currentConfig.zone, currentConfig.node, currentConfig.pod)
}

func classifyTransportError(err error) (string, bool) {
	if errors.Is(err, context.DeadlineExceeded) {
		return "timeout", true
	}
	var ne net.Error
	if errors.As(err, &ne) && ne.Timeout() {
		return "timeout", true
	}
	if errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) ||
		errors.Is(err, syscall.ECONNRESET) || errors.Is(err, syscall.EPIPE) ||
		strings.Contains(err.Error(), "connection reset") ||
		strings.Contains(err.Error(), "broken pipe") ||
		strings.Contains(err.Error(), "unexpected EOF") {
		return "network", true
	}
	var oe *net.OpError
	if errors.As(err, &oe) && oe.Op == "dial" {
		return "network", false
	}
	var ue *url.Error
	if errors.As(err, &ue) {
		if ue.Timeout() {
			return "timeout", true
		}
	}
	return "network", false
}

func httpReason(status int) string {
	switch {
	case status == http.StatusTooManyRequests:
		return "http_429"
	case status >= 500:
		return "http_5xx"
	default:
		return "other"
	}
}

func itemReason(status int) string {
	switch {
	case status == http.StatusTooManyRequests:
		return "http_429"
	case status >= 500:
		return "http_5xx"
	default:
		return "other"
	}
}

func buildBulkBody(docs []docItem) []byte {
	var buf bytes.Buffer
	for _, d := range docs {
		fmt.Fprintf(&buf, `{"index":{"_index":"%s","_id":"%s"}}`+"\n", indexName, d.id)
		buf.Write(d.body)
		buf.WriteByte('\n')
	}
	return buf.Bytes()
}

func postBulkOnce(client *http.Client, es string, body []byte) (int, []byte, error) {
	start := time.Now()
	defer func() { bulkDurH.Observe(time.Since(start).Seconds()) }()
	req, err := http.NewRequest(http.MethodPost, es+"/"+indexName+"/_bulk", bytes.NewReader(body))
	if err != nil {
		return 0, nil, err
	}
	req.Header.Set("Content-Type", "application/x-ndjson")
	resp, err := client.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()
	raw, readErr := io.ReadAll(resp.Body)
	if readErr != nil {
		return resp.StatusCode, raw, readErr
	}
	return resp.StatusCode, raw, nil
}

func sleepBackoff(base time.Duration, attempt int) {
	if base <= 0 {
		return
	}
	d := base
	for i := 1; i < attempt; i++ {
		d *= 2
		if d > 10*time.Second {
			d = 10 * time.Second
			break
		}
	}
	time.Sleep(d)
}

// postBulkBatch отправляет пачку документов, повторяет только неуспешные
// документы с теми же _id (идемпотентно) и пишет журнал попыток в stdout.
func postBulkBatch(client *http.Client, es string, docs []docItem, retries int, backoff time.Duration) {
	pending := docs
	for attempt := 1; len(pending) > 0; attempt++ {
		body := buildBulkBody(pending)
		status, raw, err := postBulkOnce(client, es, body)
		if err != nil {
			reason, ambiguous := classifyTransportError(err)
			bulkErrorsC.WithLabelValues(reason).Inc()
			if ambiguous {
				bulkAmbiguousC.Add(float64(len(pending)))
				ids := make([]string, len(pending))
				for i, d := range pending {
					ids[i] = d.id
				}
				logAmbiguous(ids, reason)
			}
			if attempt <= retries {
				bulkRetriesC.WithLabelValues(reason).Inc()
				sleepBackoff(backoff, attempt)
				continue
			}
			bulkErrC.Add(float64(len(pending)))
			for _, d := range pending {
				logErr(d.id, reason)
			}
			return
		}
		if status == http.StatusTooManyRequests || status >= 500 {
			reason := httpReason(status)
			bulkErrorsC.WithLabelValues(reason).Inc()
			if attempt <= retries {
				bulkRetriesC.WithLabelValues(reason).Inc()
				sleepBackoff(backoff, attempt)
				continue
			}
			bulkErrC.Add(float64(len(pending)))
			for _, d := range pending {
				logErr(d.id, reason)
			}
			return
		}
		if status >= 300 {
			bulkErrorsC.WithLabelValues("other").Inc()
			bulkErrC.Add(float64(len(pending)))
			for _, d := range pending {
				logErr(d.id, fmt.Sprintf("http_%d", status))
			}
			return
		}
		var parsed bulkResponse
		if err := json.Unmarshal(raw, &parsed); err != nil || len(parsed.Items) != len(pending) {
			bulkErrorsC.WithLabelValues("other").Inc()
			bulkAmbiguousC.Add(float64(len(pending)))
			ids := make([]string, len(pending))
			for i, d := range pending {
				ids[i] = d.id
			}
			logAmbiguous(ids, "bad_response")
			if attempt <= retries {
				bulkRetriesC.WithLabelValues("other").Inc()
				sleepBackoff(backoff, attempt)
				continue
			}
			bulkErrC.Add(float64(len(pending)))
			for _, d := range pending {
				logErr(d.id, "bad_response")
			}
			return
		}
		var retryDocs []docItem
		retryReason := ""
		for i, item := range parsed.Items {
			st := item.Index.Status
			if st < 300 {
				bulkOKC.Inc()
				logID(pending[i].id)
				continue
			}
			reason := itemReason(st)
			bulkErrorsC.WithLabelValues(reason).Inc()
			if (st == http.StatusTooManyRequests || st >= 500) && attempt <= retries {
				retryDocs = append(retryDocs, pending[i])
				if retryReason == "" {
					retryReason = reason
				}
				continue
			}
			bulkErrC.Inc()
			logErr(pending[i].id, reason)
		}
		if len(retryDocs) == 0 {
			return
		}
		if retryReason == "" {
			retryReason = "other"
		}
		bulkRetriesC.WithLabelValues(retryReason).Inc()
		sleepBackoff(backoff, attempt)
		pending = retryDocs
	}
}

// postBulk оставлен для совместимости с тестами: одна пачка из одного документа.
func postBulk(es string, body []byte) error {
	var meta struct {
		ID string `json:"id"`
	}
	if err := json.Unmarshal(body, &meta); err != nil {
		bulkErrC.Inc()
		return err
	}
	client := newHTTPClient(10 * time.Second)
	beforeOK := testCounterValue(bulkOKC)
	beforeErr := testCounterValue(bulkErrC)
	postBulkBatch(client, es, []docItem{{id: meta.ID, body: body}}, 0, 0)
	if testCounterValue(bulkOKC) != beforeOK {
		return nil
	}
	if testCounterValue(bulkErrC) != beforeErr {
		return fmt.Errorf("bulk failed")
	}
	return nil
}

func testCounterValue(c prometheus.Counter) float64 {
	m := &dto.Metric{}
	_ = c.Write(m)
	return m.GetCounter().GetValue()
}

func searchLoop(client *http.Client, es string, retries int, backoff time.Duration) {
	queries := []searchQuery{
		{name: "match_all", body: `{"size":1,"query":{"match_all":{}}}`},
		{name: "term", body: `{"size":1,"query":{"term":{"zone":"ru-central1-a"}}}`},
		{name: "range", body: `{"size":1,"query":{"range":{"ts":{"gte":"now-1h"}}}}`},
		{name: "aggregation", body: `{"size":0,"aggs":{"by_zone":{"terms":{"field":"zone.keyword"}}}}`},
	}
	for i := 0; ; i++ {
		q := queries[i%len(queries)]
		searchOnce(client, es, q, retries, backoff)
	}
}

func searchOnce(client *http.Client, es string, q searchQuery, retries int, backoff time.Duration) {
	fail := func(reason string, retryable bool, attempt int) bool {
		searchErrorsC.WithLabelValues(q.name, reason).Inc()
		if retryable && attempt <= retries {
			searchRetriesC.WithLabelValues(q.name, reason).Inc()
			sleepBackoff(backoff, attempt)
			return true
		}
		searchErrC.Inc()
		return false
	}
	for attempt := 1; attempt <= retries+1; attempt++ {
		start := time.Now()
		resp, err := client.Post(es+"/"+indexName+"/_search", "application/json", bytes.NewReader([]byte(q.body)))
		dur := time.Since(start)
		searchDurH.Observe(dur.Seconds())
		if err != nil {
			reason, _ := classifyTransportError(err)
			if fail(reason, true, attempt) {
				continue
			}
			return
		}
		raw, readErr := io.ReadAll(resp.Body)
		resp.Body.Close()
		if readErr != nil {
			reason, _ := classifyTransportError(readErr)
			if fail(reason, true, attempt) {
				continue
			}
			return
		}
		if resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode >= 500 {
			reason := httpReason(resp.StatusCode)
			if fail(reason, true, attempt) {
				continue
			}
			return
		}
		if resp.StatusCode >= 300 {
			fail("other", false, attempt)
			return
		}
		var parsed searchResponse
		if err := json.Unmarshal(raw, &parsed); err != nil {
			fail("other", false, attempt)
			return
		}
		if parsed.TimedOut {
			searchTimedOutC.Inc()
			if fail("timed_out", true, attempt) {
				continue
			}
			return
		}
		if parsed.Shards.Failed > 0 {
			searchShardsFailedC.Add(float64(parsed.Shards.Failed))
			if fail("shard_failed", true, attempt) {
				continue
			}
			return
		}
		searchOKC.Inc()
		return
	}
}

func main() {
	es := flag.String("es", os.Getenv("ES_URL"), "elasticsearch url")
	bulkBatch := flag.Int("bulk-batch", envInt("BULK_BATCH", 100), "documents per bulk request (1-1000)")
	bulkRetries := flag.Int("bulk-retries", envInt("BULK_RETRIES", 3), "retries per bulk request")
	searchRetries := flag.Int("search-retries", envInt("SEARCH_RETRIES", 1), "retries per search request")
	timeout := flag.Duration("timeout", envDuration("REQUEST_TIMEOUT", 10*time.Second), "HTTP request timeout")
	backoff := flag.Duration("retry-backoff", envDuration("RETRY_BACKOFF", 200*time.Millisecond), "base retry backoff")
	indexShardsFlag := flag.Int("index-shards", envInt("INDEX_SHARDS", indexShards), "number_of_shards for created index")
	indexReplicasFlag := flag.Int("index-replicas", envInt("INDEX_REPLICAS", indexReplicas), "number_of_replicas for created index")
	flag.Parse()
	if *es == "" {
		fmt.Fprintln(os.Stderr, "ES_URL")
		os.Exit(1)
	}
	if *bulkBatch < 1 || *bulkBatch > 1000 {
		fmt.Fprintln(os.Stderr, "-bulk-batch должен быть от 1 до 1000")
		os.Exit(1)
	}
	if *bulkRetries < 0 {
		*bulkRetries = 0
	}
	if *searchRetries < 0 {
		*searchRetries = 0
	}
	if *indexShardsFlag < 1 || *indexReplicasFlag < 0 {
		fmt.Fprintln(os.Stderr, "-index-shards/-index-replicas вне допустимых значений")
		os.Exit(1)
	}
	node := os.Getenv("NODE_NAME")
	zone := detectZone(node)
	currentConfig = config{
		es:            *es,
		bulkBatch:     *bulkBatch,
		bulkRetries:   *bulkRetries,
		searchRetries: *searchRetries,
		timeout:       *timeout,
		backoff:       *backoff,
		node:          node,
		pod:           os.Getenv("POD_NAME"),
		zone:          zone,
		indexShards:   *indexShardsFlag,
		indexReplicas: *indexReplicasFlag,
	}
	bulkBatchGauge.Set(float64(*bulkBatch))
	configGauge.WithLabelValues(fmt.Sprintf("%d", *bulkBatch), fmt.Sprintf("%d", *bulkRetries),
		fmt.Sprintf("%d", *searchRetries), timeout.String(), zone,
		fmt.Sprintf("%d", *indexShardsFlag), fmt.Sprintf("%d", *indexReplicasFlag)).Set(1)
	prometheus.MustRegister(bulkOKC, bulkErrC, searchOKC, searchErrC, bulkDurH, searchDurH,
		bulkErrorsC, searchErrorsC, bulkRetriesC, searchRetriesC, bulkAmbiguousC,
		searchShardsFailedC, searchTimedOutC, bulkBatchGauge, configGauge)
	go http.ListenAndServe(":8080", promhttp.Handler())
	client := newHTTPClient(*timeout)
	ensureIndex(*es)
	go searchLoop(client, *es, *searchRetries, *backoff)
	bulkLoop(client, *es, *bulkBatch, *bulkRetries, *backoff)
}

// detectZone читает метку topology.kubernetes.io/zone своей ноды через API
// Kubernetes (в поде есть service account token). Если доступа нет — пустая зона.
func detectZone(node string) string {
	if z := os.Getenv("ZONE"); z != "" {
		return z
	}
	if node == "" {
		return ""
	}
	host := os.Getenv("KUBERNETES_SERVICE_HOST")
	port := os.Getenv("KUBERNETES_SERVICE_PORT")
	if host == "" || port == "" {
		return ""
	}
	token, err := os.ReadFile("/var/run/secrets/kubernetes.io/serviceaccount/token")
	if err != nil {
		return ""
	}
	ca, _ := os.ReadFile("/var/run/secrets/kubernetes.io/serviceaccount/ca.crt")
	pool := x509.NewCertPool()
	if len(ca) > 0 {
		pool.AppendCertsFromPEM(ca)
	}
	tr := &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool, MinVersion: tls.VersionTLS12}}
	client := &http.Client{Timeout: 3 * time.Second, Transport: tr}
	req, err := http.NewRequest(http.MethodGet,
		fmt.Sprintf("https://%s:%s/api/v1/nodes/%s", host, port, url.PathEscape(node)), nil)
	if err != nil {
		return ""
	}
	req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(string(token)))
	resp, err := client.Do(req)
	if err != nil {
		return ""
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 300 {
		return ""
	}
	var parsed struct {
		Metadata struct {
			Labels map[string]string `json:"labels"`
		} `json:"metadata"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&parsed); err != nil {
		return ""
	}
	return parsed.Metadata.Labels["topology.kubernetes.io/zone"]
}

func ensureIndex(es string) {
	create := fmt.Sprintf(`{"settings":{"number_of_shards":%d,"number_of_replicas":%d}}`, currentConfig.indexShards, currentConfig.indexReplicas)
	client := newHTTPClient(5 * time.Second)
	for {
		req, _ := http.NewRequest(http.MethodPut, es+"/"+indexName, stringsReader(create))
		req.Header.Set("Content-Type", "application/json")
		resp, err := client.Do(req)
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
			// Логируем и доводим число реплик до indexReplicas, см. AGENTS.md.
			fmt.Fprintf(os.Stderr, "ensureIndex: %s already exists (http %d), ensuring replicas\n", indexName, code)
			if ensureReplicas(client, es) {
				return
			}
			continue
		}
		fmt.Fprintf(os.Stderr, "ensureIndex: PUT %s => http %d, retry\n", indexName, code)
		time.Sleep(2 * time.Second)
	}
}

func ensureReplicas(client *http.Client, es string) bool {
	body := fmt.Sprintf(`{"index":{"number_of_replicas":%d}}`, currentConfig.indexReplicas)
	req, _ := http.NewRequest(http.MethodPut, es+"/"+indexName+"/_settings", stringsReader(body))
	req.Header.Set("Content-Type", "application/json")
	resp, err := client.Do(req)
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

func stringsReader(s string) *bytes.Reader { return bytes.NewReader([]byte(s)) }

func bulkLoop(client *http.Client, es string, batch, retries int, backoff time.Duration) {
	for {
		docs := make([]docItem, 0, batch)
		for i := 0; i < batch; i++ {
			id := nextID()
			docs = append(docs, docItem{id: id, body: doc(id, time.Now(), currentConfig.zone)})
		}
		postBulkBatch(client, es, docs, retries, backoff)
	}
}
