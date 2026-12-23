package main

import (
	"compress/gzip"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"math/rand/v2"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"time"
)

type contender struct {
	ID          string   `json:"id"`
	Label       string   `json:"label"`
	Cmd         string   `json:"cmd"`
	Pre         []string `json:"pre"`
	SizePath    string   `json:"sizePath"`
	BinaryBytes int64    `json:"binaryBytes"`
	GzipBytes   int64    `json:"gzipBytes"`
	Fresh       bool     `json:"fresh"`
}

type sample struct {
	WallUs       float64 `json:"wall_us"`
	UserUs       float64 `json:"user_us"`
	SysUs        float64 `json:"sys_us"`
	TreeMaxRssKb float64 `json:"tree_maxrss_kb"`
	SelfPeakKb   float64 `json:"self_peak_kb"`
	LiveMedKb    float64 `json:"live_med_kb"`
	LiveMaxKb    float64 `json:"live_max_kb"`
	Minflt       float64 `json:"minflt"`
	Majflt       float64 `json:"majflt"`
	Nvcsw        float64 `json:"nvcsw"`
	Nivcsw       float64 `json:"nivcsw"`
	Code         int     `json:"code"`
	Signal       int     `json:"signal"`
}

type stat struct {
	N      int     `json:"n"`
	Median float64 `json:"median"`
	P25    float64 `json:"p25"`
	P75    float64 `json:"p75"`
	P95    float64 `json:"p95"`
	Min    float64 `json:"min"`
	Max    float64 `json:"max"`
	CILo   float64 `json:"ci95Lo"`
	CIHi   float64 `json:"ci95Hi"`
}

type server struct {
	mu    sync.Mutex
	ready map[string]int
	pings int
}

func (s *server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if strings.HasPrefix(r.URL.Path, "/ready/") {
		s.mu.Lock()
		left := s.ready[r.URL.Path]
		if left > 0 {
			s.ready[r.URL.Path] = left - 1
		}
		s.mu.Unlock()
		if left > 0 {
			w.WriteHeader(503)
			_, _ = io.WriteString(w, "warming")
			return
		}
		_, _ = io.WriteString(w, `{"ready":true}`)
		return
	}
	_, _ = io.Copy(io.Discard, r.Body)
	s.mu.Lock()
	s.pings++
	s.mu.Unlock()
	w.Header().Set("content-type", "application/json")
	_, _ = io.WriteString(w, `{"ok":true}`)
}

func pct(sorted []float64, p float64) float64 {
	if len(sorted) == 0 {
		return 0
	}
	pos := p * float64(len(sorted)-1)
	lo := int(pos)
	hi := min(lo+1, len(sorted)-1)
	frac := pos - float64(lo)
	return sorted[lo]*(1-frac) + sorted[hi]*frac
}

func summarize(xs []float64) stat {
	s := slices.Clone(xs)
	slices.Sort(s)
	if len(s) == 0 {
		return stat{}
	}
	r := rand.New(rand.NewPCG(20261212, 7))
	meds := make([]float64, 2000)
	buf := make([]float64, len(s))
	for i := range meds {
		for j := range buf {
			buf[j] = s[r.IntN(len(s))]
		}
		slices.Sort(buf)
		meds[i] = pct(buf, 0.5)
	}
	slices.Sort(meds)
	return stat{
		N: len(s), Median: pct(s, 0.5), P25: pct(s, 0.25), P75: pct(s, 0.75), P95: pct(s, 0.95),
		Min: s[0], Max: s[len(s)-1], CILo: pct(meds, 0.025), CIHi: pct(meds, 0.975),
	}
}

func measureSizes(p string) (int64, int64) {
	data, err := os.ReadFile(p)
	if err != nil {
		return 0, 0
	}
	var count int64
	cw := &countWriter{n: &count}
	gz, _ := gzip.NewWriterLevel(cw, gzip.BestCompression)
	_, _ = gz.Write(data)
	_ = gz.Close()
	return int64(len(data)), count
}

type countWriter struct{ n *int64 }

func (c *countWriter) Write(p []byte) (int, error) {
	*c.n += int64(len(p))
	return len(p), nil
}

var runnerPath string

func measure(c contender, sampleMs int, args ...string) (sample, error) {
	tmp, err := os.CreateTemp("", "runner-*.json")
	if err != nil {
		return sample{}, err
	}
	defer os.Remove(tmp.Name())
	defer tmp.Close()
	full := []string{}
	if sampleMs > 0 {
		full = append(full, "-s", fmt.Sprint(sampleMs))
	}
	cmdPath := c.Cmd
	if c.Fresh {
		fresh, ferr := freshCopy(c.Cmd)
		if ferr != nil {
			return sample{}, ferr
		}
		defer os.Remove(fresh)
		cmdPath = fresh
	}
	full = append(full, "--", cmdPath)
	full = append(full, c.Pre...)
	full = append(full, args...)
	cmd := exec.Command(runnerPath, full...)
	devnull, _ := os.OpenFile(os.DevNull, os.O_RDWR, 0)
	defer devnull.Close()
	cmd.Stdin, cmd.Stdout, cmd.Stderr = devnull, devnull, devnull
	cmd.ExtraFiles = []*os.File{tmp}
	_ = cmd.Run()
	raw, err := os.ReadFile(tmp.Name())
	if err != nil {
		return sample{}, err
	}
	var s sample
	if err := json.Unmarshal(raw, &s); err != nil {
		return sample{}, fmt.Errorf("runner output %q: %w", raw, err)
	}
	return s, nil
}

func freshCopy(src string) (string, error) {
	data, err := os.ReadFile(src)
	if err != nil {
		return "", err
	}
	dst := filepath.Join(os.TempDir(), fmt.Sprintf("oops-fresh-%d-%d", os.Getpid(), time.Now().UnixNano()))
	return dst, os.WriteFile(dst, data, 0o755)
}

type workload struct {
	ID       string
	Rounds   int
	SampleMs int
	Only     func(contender) bool
	Args     func(c contender, run string) []string
}

func main() {
	config := flag.String("config", "", "contenders JSON")
	out := flag.String("out", "results.json", "output JSON")
	flag.StringVar(&runnerPath, "runner", "", "runner binary")
	https := flag.String("https", "https://oops.weship.work/healthz", "remote HTTPS URL ('' to skip)")
	sleepBin := flag.String("sleep", "/bin/sleep", "sleep binary")
	only := flag.String("only", "", "comma-separated workload ids")
	flag.Parse()

	raw, err := os.ReadFile(*config)
	if err != nil {
		panic(err)
	}
	var contenders []contender
	if err := json.Unmarshal(raw, &contenders); err != nil {
		panic(err)
	}
	for i := range contenders {
		sp := contenders[i].SizePath
		if sp == "" {
			sp = contenders[i].Cmd
		}
		contenders[i].BinaryBytes, contenders[i].GzipBytes = measureSizes(sp)
	}

	srv := &server{ready: map[string]int{}}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		panic(err)
	}
	go func() { _ = http.Serve(ln, srv) }()
	base := "http://" + ln.Addr().String()

	native := func(c contender) bool { return len(c.Pre) == 0 }
	workloads := []workload{
		{ID: "startup", Rounds: 40, Args: func(_ contender, _ string) []string { return []string{"--version"} }},
		{ID: "firstExec", Rounds: 8, Only: native, Args: func(_ contender, _ string) []string { return []string{"--version"} }},
		{ID: "ping", Rounds: 40, Args: func(_ contender, run string) []string {
			return []string{"ping", "--url", base + "/ping/" + run, "--msg", "ok"}
		}},
		{ID: "until", Rounds: 15, Args: func(_ contender, run string) []string {
			srv.mu.Lock()
			srv.ready["/ready/"+run] = 3
			srv.mu.Unlock()
			return []string{"until", "--url", base + "/ping/" + run, "--check-http", base + "/ready/" + run, "--interval", "100", "--deadline", "5000"}
		}},
		{ID: "wrapIdle", Rounds: 4, SampleMs: 50, Args: func(_ contender, run string) []string {
			return []string{"wrap", "--url", base + "/ping/" + run, "--", *sleepBin, "2"}
		}},
		{ID: "wrapNoisy5m", Rounds: 10, Args: func(_ contender, run string) []string {
			return []string{"wrap", "--url", base + "/ping/" + run, "--", "/bin/sh", "-c", "dd if=/dev/zero bs=65536 count=80 2>/dev/null | tr '\\0' 'x' >&2"}
		}},
	}
	if *https != "" {
		workloads = append(workloads, workload{ID: "https", Rounds: 15, Args: func(_ contender, run string) []string {
			return []string{"until", "--url", base + "/ping/" + run, "--check-http", *https, "--interval", "200", "--deadline", "10000"}
		}})
	}

	type result struct {
		Workload  string          `json:"workload"`
		Contender string          `json:"contender"`
		Failures  int             `json:"failures"`
		Stats     map[string]stat `json:"stats"`
	}
	results := []result{}
	order := slices.Clone(contenders)
	rng := rand.New(rand.NewPCG(20261212, 99))
	runID := 0

	for _, w := range workloads {
		if *only != "" && !slices.Contains(strings.Split(*only, ","), w.ID) {
			continue
		}
		bucket := map[string][]sample{}
		fails := map[string]int{}
		fmt.Fprintf(os.Stderr, "workload %s x%d\n", w.ID, w.Rounds)
		for r := 0; r < w.Rounds+1; r++ {
			rng.Shuffle(len(order), func(i, j int) { order[i], order[j] = order[j], order[i] })
			for _, c := range order {
				if w.Only != nil && !w.Only(c) {
					continue
				}
				if w.ID == "firstExec" {
					c.Fresh = true
				}
				runID++
				s, err := measure(c, w.SampleMs, w.Args(c, fmt.Sprintf("r%d", runID))...)
				if r == 0 && w.ID != "firstExec" {
					continue
				}
				if err != nil || s.Code != 0 {
					fails[c.ID]++
					continue
				}
				bucket[c.ID] = append(bucket[c.ID], s)
			}
		}
		for _, c := range contenders {
			ss := bucket[c.ID]
			if len(ss) == 0 && fails[c.ID] == 0 {
				continue
			}
			col := func(f func(sample) float64) []float64 {
				out := make([]float64, len(ss))
				for i, s := range ss {
					out[i] = f(s)
				}
				return out
			}
			stats := map[string]stat{
				"wallMs":       summarize(col(func(s sample) float64 { return s.WallUs / 1000 })),
				"cpuMs":        summarize(col(func(s sample) float64 { return (s.UserUs + s.SysUs) / 1000 })),
				"selfPeakMiB":  summarize(col(func(s sample) float64 { return s.SelfPeakKb / 1024 })),
				"treeMaxRssMiB": summarize(col(func(s sample) float64 { return s.TreeMaxRssKb / 1024 })),
				"minflt":       summarize(col(func(s sample) float64 { return s.Minflt })),
				"ctxSwitches":  summarize(col(func(s sample) float64 { return s.Nvcsw + s.Nivcsw })),
			}
			if w.SampleMs > 0 {
				stats["liveRssMiB"] = summarize(col(func(s sample) float64 { return s.LiveMedKb / 1024 }))
			}
			results = append(results, result{Workload: w.ID, Contender: c.ID, Failures: fails[c.ID], Stats: stats})
			fmt.Fprintf(os.Stderr, "  %-20s wall %7.2f ms [%7.2f..%7.2f]  cpu %6.2f ms  self %5.2f MiB  tree %5.2f MiB fails=%d\n",
				c.ID, stats["wallMs"].Median, stats["wallMs"].CILo, stats["wallMs"].CIHi, stats["cpuMs"].Median,
				stats["selfPeakMiB"].Median, stats["treeMaxRssMiB"].Median, fails[c.ID])
		}
	}

	doc := map[string]any{
		"generatedAt": time.Now().UTC().Format(time.RFC3339),
		"goos":        runtime.GOOS,
		"goarch":      runtime.GOARCH,
		"cpus":        runtime.NumCPU(),
		"contenders":  contenders,
		"results":     results,
	}
	f, err := os.Create(*out)
	if err != nil {
		panic(err)
	}
	enc := json.NewEncoder(f)
	enc.SetIndent("", "  ")
	_ = enc.Encode(doc)
	_ = f.Close()
	fmt.Fprintf(os.Stderr, "saved %s\n", *out)
}
