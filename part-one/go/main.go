package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"os/signal"
	"runtime"
	"runtime/debug"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode/utf8"
)

const (
	version            = "0.2.0"
	defaultOrigin      = "https://oops.weship.work"
	defaultTimeoutMs   = 5000
	defaultIntervalMs  = 250
	defaultDeadlineMs  = 60000
	maxMsgLen          = 512
	maxStderrTailBytes = 2048
	stderrGraceMs      = 200
	maxResponseDrain   = 4096
)

type pingPayload struct {
	Status string `json:"status"`
	Msg    string `json:"msg,omitempty"`
	Ping   *int64 `json:"ping,omitempty"`
}

type tailBuffer struct {
	mu    sync.Mutex
	limit int
	buf   []byte
	out   io.Writer
}

func (t *tailBuffer) Write(p []byte) (int, error) {
	if t.out != nil {
		_, _ = t.out.Write(p)
	}
	t.mu.Lock()
	if len(p) >= t.limit {
		t.buf = append(t.buf[:0], p[len(p)-t.limit:]...)
	} else {
		t.buf = append(t.buf, p...)
		if len(t.buf) > t.limit {
			t.buf = append(t.buf[:0], t.buf[len(t.buf)-t.limit:]...)
		}
	}
	t.mu.Unlock()
	return len(p), nil
}

func (t *tailBuffer) Bytes() []byte {
	t.mu.Lock()
	cp := make([]byte, len(t.buf))
	copy(cp, t.buf)
	t.mu.Unlock()
	return cp
}

func collapseWS(raw string) string {
	clean := strings.ToValidUTF8(raw, "\uFFFD")
	return strings.Join(strings.Fields(clean), " ")
}

func floorUTF8Boundary(s string, maxBytes int) int {
	if len(s) <= maxBytes {
		return len(s)
	}
	i := maxBytes
	for i > 0 && !utf8.RuneStart(s[i]) {
		i--
	}
	return i
}

func ceilUTF8Boundary(s string, startBytes int) int {
	if startBytes >= len(s) {
		return len(s)
	}
	i := startBytes
	for i < len(s) && !utf8.RuneStart(s[i]) {
		i++
	}
	return i
}

func capHead(raw string) string {
	s := collapseWS(raw)
	return s[:floorUTF8Boundary(s, maxMsgLen)]
}

func capWithTail(prefix, rawTail string) string {
	tail := collapseWS(rawTail)
	if tail == "" {
		return prefix
	}
	if len(prefix)+2+len(tail) <= maxMsgLen {
		return prefix + ": " + tail
	}
	if len(prefix)+5 >= maxMsgLen {
		return prefix[:floorUTF8Boundary(prefix, maxMsgLen)]
	}
	budget := maxMsgLen - len(prefix) - 5
	start := ceilUTF8Boundary(tail, len(tail)-budget)
	return prefix + ": ..." + tail[start:]
}

func marshalPayload(p pingPayload) ([]byte, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(p); err != nil {
		return nil, err
	}
	return bytes.TrimSuffix(buf.Bytes(), []byte("\n")), nil
}

func resolveURL(rawURL, token, origin string) (string, error) {
	if strings.TrimSpace(rawURL) != "" {
		return strings.TrimSpace(rawURL), nil
	}
	if strings.TrimSpace(token) != "" {
		base := strings.TrimSpace(origin)
		if base == "" {
			base = strings.TrimSpace(os.Getenv("OOPS_ORIGIN"))
		}
		if base == "" {
			base = defaultOrigin
		}
		base = strings.TrimRight(base, "/")
		return base + "/ping/" + url.PathEscape(strings.TrimSpace(token)), nil
	}
	if envURL := strings.TrimSpace(os.Getenv("OOPS_HEARTBEAT_URL")); envURL != "" {
		return envURL, nil
	}
	return "", errors.New("provide --url <push-url>, --token <hb_token>, or OOPS_HEARTBEAT_URL")
}

func newHeartbeatClient() *http.Client {
	return &http.Client{
		CheckRedirect: func(_ *http.Request, _ []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
}

func sendHeartbeat(client *http.Client, targetURL, status, msg string, pingMs *int64, timeoutMs int) error {
	body, err := marshalPayload(pingPayload{
		Status: status,
		Msg:    msg,
		Ping:   pingMs,
	})
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(timeoutMs)*time.Millisecond)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, targetURL, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("User-Agent", "oops-monitor/"+version+" (go)")
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, maxResponseDrain))
	_ = resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return fmt.Errorf("heartbeat endpoint returned HTTP %d", resp.StatusCode)
	}
	return nil
}

func readFlag(args []string, i int, name string) (string, int, error) {
	arg := args[i]
	if strings.HasPrefix(arg, name+"=") {
		return arg[len(name)+1:], i, nil
	}
	if i+1 >= len(args) {
		return "", i, fmt.Errorf("missing value for %s", name)
	}
	return args[i+1], i + 1, nil
}

func parsePositiveInt(raw, name string) (int, error) {
	v, err := strconv.Atoi(raw)
	if err != nil || v <= 0 {
		return 0, fmt.Errorf("%s must be a positive integer", name)
	}
	return v, nil
}

func usage() {
	fmt.Print(`oops-monitor - ultra-lightweight heartbeat reporter

Usage:
  oops-monitor ping --url <url> [--status up|down] [--msg <text>] [--ping <ms>] [--timeout <ms>]
  oops-monitor until --url <url> --check-http <url> [--interval <ms>] [--deadline <ms>] [--timeout <ms>] [--msg <text>]
  oops-monitor wrap --url <url> [--timeout <ms>] [--msg <text>] -- <command...>
`)
}

func runPing(args []string) int {
	var rawURL, token, origin, msg string
	status := "up"
	timeoutMs := defaultTimeoutMs
	var pingPtr *int64

	for i := 0; i < len(args); i++ {
		arg := args[i]
		var val string
		var err error
		switch {
		case arg == "--url" || strings.HasPrefix(arg, "--url="):
			val, i, err = readFlag(args, i, "--url")
			rawURL = val
		case arg == "--token" || strings.HasPrefix(arg, "--token="):
			val, i, err = readFlag(args, i, "--token")
			token = val
		case arg == "--origin" || strings.HasPrefix(arg, "--origin="):
			val, i, err = readFlag(args, i, "--origin")
			origin = val
		case arg == "--status" || strings.HasPrefix(arg, "--status="):
			val, i, err = readFlag(args, i, "--status")
			if err == nil && val != "up" && val != "down" {
				err = errors.New("--status must be up or down")
			}
			status = val
		case arg == "--msg" || strings.HasPrefix(arg, "--msg="):
			val, i, err = readFlag(args, i, "--msg")
			msg = val
		case arg == "--ping" || strings.HasPrefix(arg, "--ping="):
			val, i, err = readFlag(args, i, "--ping")
			if err == nil {
				n, perr := strconv.ParseInt(val, 10, 64)
				if perr != nil || n < 0 {
					err = errors.New("--ping must be a non-negative integer")
				} else {
					pingPtr = &n
				}
			}
		case arg == "--timeout" || strings.HasPrefix(arg, "--timeout="):
			val, i, err = readFlag(args, i, "--timeout")
			if err == nil {
				timeoutMs, err = parsePositiveInt(val, "--timeout")
			}
		default:
			fmt.Fprintf(os.Stderr, "unknown flag: %s\n", arg)
			return 2
		}
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 2
		}
	}

	targetURL, err := resolveURL(rawURL, token, origin)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 2
	}

	client := newHeartbeatClient()
	if err := sendHeartbeat(client, targetURL, status, capHead(msg), pingPtr, timeoutMs); err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	return 0
}

func runUntil(args []string) int {
	var rawURL, token, origin, checkHTTP, msg string
	intervalMs := defaultIntervalMs
	deadlineMs := defaultDeadlineMs
	timeoutMs := defaultTimeoutMs

	for i := 0; i < len(args); i++ {
		arg := args[i]
		var val string
		var err error
		switch {
		case arg == "--url" || strings.HasPrefix(arg, "--url="):
			val, i, err = readFlag(args, i, "--url")
			rawURL = val
		case arg == "--token" || strings.HasPrefix(arg, "--token="):
			val, i, err = readFlag(args, i, "--token")
			token = val
		case arg == "--origin" || strings.HasPrefix(arg, "--origin="):
			val, i, err = readFlag(args, i, "--origin")
			origin = val
		case arg == "--check-http" || strings.HasPrefix(arg, "--check-http="):
			val, i, err = readFlag(args, i, "--check-http")
			checkHTTP = val
		case arg == "--interval" || strings.HasPrefix(arg, "--interval="):
			val, i, err = readFlag(args, i, "--interval")
			if err == nil {
				intervalMs, err = parsePositiveInt(val, "--interval")
			}
		case arg == "--deadline" || strings.HasPrefix(arg, "--deadline="):
			val, i, err = readFlag(args, i, "--deadline")
			if err == nil {
				deadlineMs, err = parsePositiveInt(val, "--deadline")
			}
		case arg == "--timeout" || strings.HasPrefix(arg, "--timeout="):
			val, i, err = readFlag(args, i, "--timeout")
			if err == nil {
				timeoutMs, err = parsePositiveInt(val, "--timeout")
			}
		case arg == "--msg" || strings.HasPrefix(arg, "--msg="):
			val, i, err = readFlag(args, i, "--msg")
			msg = val
		default:
			fmt.Fprintf(os.Stderr, "unknown flag: %s\n", arg)
			return 2
		}
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 2
		}
	}

	targetURL, err := resolveURL(rawURL, token, origin)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 2
	}
	if strings.TrimSpace(checkHTTP) == "" {
		fmt.Fprintln(os.Stderr, "provide --check-http <url>")
		return 2
	}

	checkClient := &http.Client{}
	hbClient := newHeartbeatClient()
	start := time.Now()
	deadline := time.Duration(deadlineMs) * time.Millisecond
	interval := time.Duration(intervalMs) * time.Millisecond
	reqCap := time.Duration(timeoutMs) * time.Millisecond
	lastErr := "not ready"
	cappedMsg := capHead(msg)

	for {
		elapsedBefore := time.Since(start)
		if elapsedBefore >= deadline {
			elapsed := elapsedBefore.Milliseconds()
			_ = sendHeartbeat(hbClient, targetURL, "down", capWithTail("until deadline exceeded", lastErr), &elapsed, timeoutMs)
			return 1
		}
		rem := deadline - elapsedBefore
		attemptTimeout := reqCap
		if rem < attemptTimeout {
			attemptTimeout = rem
		}

		ctx, cancel := context.WithTimeout(context.Background(), attemptTimeout)
		req, reqErr := http.NewRequestWithContext(ctx, http.MethodGet, checkHTTP, nil)
		if reqErr == nil {
			resp, doErr := checkClient.Do(req)
			if doErr == nil {
				_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, maxResponseDrain))
				_ = resp.Body.Close()
				cancel()
				elapsedAfter := time.Since(start)
				if resp.StatusCode >= 200 && resp.StatusCode < 300 && elapsedAfter <= deadline {
					elapsed := elapsedAfter.Milliseconds()
					if err := sendHeartbeat(hbClient, targetURL, "up", cappedMsg, &elapsed, timeoutMs); err != nil {
						fmt.Fprintln(os.Stderr, err)
						return 1
					}
					return 0
				}
				if resp.StatusCode >= 200 && resp.StatusCode < 300 {
					lastErr = "response arrived after deadline"
				} else {
					lastErr = fmt.Sprintf("HTTP %d", resp.StatusCode)
				}
			} else {
				cancel()
				lastErr = doErr.Error()
			}
		} else {
			cancel()
			lastErr = reqErr.Error()
		}

		elapsedNow := time.Since(start)
		if elapsedNow >= deadline {
			elapsed := elapsedNow.Milliseconds()
			_ = sendHeartbeat(hbClient, targetURL, "down", capWithTail("until deadline exceeded", lastErr), &elapsed, timeoutMs)
			return 1
		}
		sleepFor := interval
		if left := deadline - elapsedNow; left < sleepFor {
			sleepFor = left
		}
		time.Sleep(sleepFor)
	}
}

func scrubChildEnv() []string {
	raw := os.Environ()
	filtered := make([]string, 0, len(raw))
	for _, entry := range raw {
		if strings.HasPrefix(entry, "OOPS_HEARTBEAT_URL=") || strings.HasPrefix(entry, "OOPS_TOKEN=") {
			continue
		}
		filtered = append(filtered, entry)
	}
	return filtered
}

func exitCodeFromState(state *os.ProcessState) int {
	if state == nil {
		return 1
	}
	if ws, ok := state.Sys().(syscall.WaitStatus); ok {
		if ws.Signaled() {
			return 128 + int(ws.Signal())
		}
		return ws.ExitStatus()
	}
	code := state.ExitCode()
	if code < 0 {
		return 1
	}
	return code
}

func runWrap(args []string) int {
	var rawURL, token, origin, msg string
	timeoutMs := defaultTimeoutMs
	var cmdArgs []string

	for i := 0; i < len(args); i++ {
		arg := args[i]
		if arg == "--" {
			cmdArgs = args[i+1:]
			break
		}
		if !strings.HasPrefix(arg, "-") {
			cmdArgs = args[i:]
			break
		}
		var val string
		var err error
		switch {
		case arg == "--url" || strings.HasPrefix(arg, "--url="):
			val, i, err = readFlag(args, i, "--url")
			rawURL = val
		case arg == "--token" || strings.HasPrefix(arg, "--token="):
			val, i, err = readFlag(args, i, "--token")
			token = val
		case arg == "--origin" || strings.HasPrefix(arg, "--origin="):
			val, i, err = readFlag(args, i, "--origin")
			origin = val
		case arg == "--msg" || strings.HasPrefix(arg, "--msg="):
			val, i, err = readFlag(args, i, "--msg")
			msg = val
		case arg == "--timeout" || strings.HasPrefix(arg, "--timeout="):
			val, i, err = readFlag(args, i, "--timeout")
			if err == nil {
				timeoutMs, err = parsePositiveInt(val, "--timeout")
			}
		default:
			fmt.Fprintf(os.Stderr, "unknown flag: %s\n", arg)
			return 2
		}
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 2
		}
	}

	targetURL, err := resolveURL(rawURL, token, origin)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 2
	}
	if len(cmdArgs) == 0 {
		fmt.Fprintln(os.Stderr, "provide a command after --")
		return 2
	}

	sigCh := make(chan os.Signal, 4)
	signal.Notify(sigCh, syscall.SIGHUP, syscall.SIGINT, syscall.SIGQUIT, syscall.SIGTERM)
	defer signal.Stop(sigCh)

	start := time.Now()
	tail := &tailBuffer{limit: maxStderrTailBytes, out: os.Stderr}
	cmd := exec.Command(cmdArgs[0], cmdArgs[1:]...)
	cmd.Env = scrubChildEnv()
	cmd.Stdin = os.Stdin
	cmd.Stdout = os.Stdout
	cmd.Stderr = tail
	cmd.WaitDelay = stderrGraceMs * time.Millisecond

	startErr := cmd.Start()
	if startErr != nil {
		elapsed := time.Since(start).Milliseconds()
		hbClient := newHeartbeatClient()
		_ = sendHeartbeat(hbClient, targetURL, "down", capHead("spawn failed: "+startErr.Error()), &elapsed, timeoutMs)
		return 127
	}

	doneForward := make(chan struct{})
	go func() {
		for {
			select {
			case s := <-sigCh:
				if cmd.Process != nil {
					_ = cmd.Process.Signal(s)
				}
			case <-doneForward:
				return
			}
		}
	}()

	waitErr := cmd.Wait()
	close(doneForward)
	elapsed := time.Since(start).Milliseconds()

	exitCode := exitCodeFromState(cmd.ProcessState)
	status := "up"
	reportMsg := capHead(msg)
	if waitErr != nil || exitCode != 0 {
		if exitCode == 0 {
			var exitErr *exec.ExitError
			if errors.As(waitErr, &exitErr) {
				exitCode = exitCodeFromState(exitErr.ProcessState)
			}
		}
		if exitCode != 0 {
			status = "down"
			reportMsg = capWithTail(fmt.Sprintf("exit %d", exitCode), string(tail.Bytes()))
		}
	}

	hbClient := newHeartbeatClient()
	_ = sendHeartbeat(hbClient, targetURL, status, reportMsg, &elapsed, timeoutMs)
	return exitCode & 0xff
}

func main() {
	runtime.GOMAXPROCS(1)
	debug.SetGCPercent(25)

	if len(os.Args) < 2 {
		usage()
		os.Exit(2)
	}
	switch os.Args[1] {
	case "-v", "--version":
		fmt.Printf("oops-monitor %s (go)\n", version)
	case "-h", "--help":
		usage()
	case "ping":
		os.Exit(runPing(os.Args[2:]))
	case "until":
		os.Exit(runUntil(os.Args[2:]))
	case "wrap":
		os.Exit(runWrap(os.Args[2:]))
	default:
		fmt.Fprintf(os.Stderr, "unknown subcommand: %s\n", os.Args[1])
		usage()
		os.Exit(2)
	}
}
