package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"errors"
	"io"
	"net"
	"net/netip"
	"net/url"
	"os"
	"strconv"
	"strings"
)

const (
	maxHead  = 64 << 10
	readStep = 4096
)

var errEarly = errors.New("connection closed before a response")

type reply struct {
	status   int
	location string
}

type head struct {
	reply
	bodyAt  int
	length  int
	chunked bool
}

func parseTarget(raw string) (*url.URL, error) {
	u, err := url.Parse(raw)
	if err != nil {
		return nil, err
	}
	u.Scheme = strings.ToLower(u.Scheme)
	if (u.Scheme != "http" && u.Scheme != "https") || u.Hostname() == "" || u.User != nil {
		return nil, errors.New("not a usable http or https URL")
	}
	return u, nil
}

func endpoint(u *url.URL) string {
	port := u.Port()
	if port == "" {
		port = "80"
		if u.Scheme == "https" {
			port = "443"
		}
	}
	return net.JoinHostPort(u.Hostname(), port)
}

func setting(upper, lower string) string {
	if v := strings.TrimSpace(os.Getenv(lower)); v != "" {
		return v
	}
	return strings.TrimSpace(os.Getenv(upper))
}

func exempt(list string, u *url.URL) bool {
	host := strings.ToLower(u.Hostname())
	_, port, _ := net.SplitHostPort(endpoint(u))
	addr, addrErr := netip.ParseAddr(host)
	for _, entry := range strings.Split(strings.ToLower(list), ",") {
		entry = strings.TrimSpace(entry)
		if entry == "*" {
			return true
		}
		if block, err := netip.ParsePrefix(entry); err == nil {
			if addrErr == nil && block.Contains(addr) {
				return true
			}
			continue
		}
		if name, p, err := net.SplitHostPort(entry); err == nil {
			if p != port {
				continue
			}
			entry = name
		}
		entry = strings.TrimPrefix(strings.TrimPrefix(entry, "*"), ".")
		if entry != "" && (host == entry || strings.HasSuffix(host, "."+entry)) {
			return true
		}
	}
	return false
}

func proxyFor(u *url.URL) (*url.URL, error) {
	raw := setting("HTTP_PROXY", "http_proxy")
	if u.Scheme == "https" {
		raw = setting("HTTPS_PROXY", "https_proxy")
	}
	if raw == "" {
		return nil, nil
	}
	host := u.Hostname()
	addr, err := netip.ParseAddr(host)
	if host == "localhost" || (err == nil && addr.IsLoopback()) || exempt(setting("NO_PROXY", "no_proxy"), u) {
		return nil, nil
	}
	if !strings.Contains(raw, "://") {
		raw = "http://" + raw
	}
	proxy, err := parseTarget(raw)
	if err != nil {
		return nil, err
	}
	if proxy.Scheme != "http" {
		return nil, errors.New("an https proxy is not supported")
	}
	return proxy, nil
}

func parseHead(raw []byte) (head, bool, error) {
	end := bytes.Index(raw, []byte("\r\n\r\n"))
	if end < 0 {
		if len(raw) > maxHead {
			return head{}, false, errors.New("response head is too large")
		}
		return head{}, false, nil
	}
	first, rest, _ := strings.Cut(string(raw[:end]), "\r\n")
	if len(first) < 12 || !strings.HasPrefix(first, "HTTP/1.") {
		return head{}, false, errors.New("response is not HTTP/1")
	}
	status, err := strconv.Atoi(first[9:12])
	if err != nil || status < 100 {
		return head{}, false, errors.New("response has a bad status")
	}
	h := head{reply: reply{status: status}, bodyAt: end + 4, length: -1}
	for rest != "" {
		var line string
		line, rest, _ = strings.Cut(rest, "\r\n")
		name, value, _ := strings.Cut(line, ":")
		value = strings.TrimSpace(value)
		switch {
		case strings.EqualFold(name, "location"):
			h.location = value
		case strings.EqualFold(name, "content-length"):
			if n, err := strconv.Atoi(value); err == nil {
				h.length = n
			}
		case strings.EqualFold(name, "transfer-encoding"):
			h.chunked = true
		}
	}
	return h, true, nil
}

func (h head) drained(body []byte) bool {
	switch {
	case len(body) >= maxResponseDrain || h.status == 204 || h.status == 304:
		return true
	case h.chunked:
		return bytes.HasSuffix(body, []byte("0\r\n\r\n"))
	}
	return h.length >= 0 && len(body) >= h.length
}

func exchange(conn net.Conn, request []byte, tunnel bool) (reply, error) {
	if _, err := conn.Write(request); err != nil {
		return reply{}, err
	}
	inbox := make([]byte, 0, readStep)
	step := make([]byte, readStep)
	if tunnel {
		step = step[:1]
	}
	for {
		for {
			h, ready, err := parseHead(inbox)
			if err != nil {
				return reply{}, err
			}
			if !ready {
				break
			}
			if h.status < 200 {
				inbox = inbox[h.bodyAt:]
				continue
			}
			if tunnel || h.drained(inbox[h.bodyAt:]) {
				return h.reply, nil
			}
			break
		}
		n, err := conn.Read(step)
		inbox = append(inbox, step[:n]...)
		if err != nil && n == 0 {
			if h, ready, _ := parseHead(inbox); ready && h.status >= 200 {
				return h.reply, nil
			}
			if errors.Is(err, io.EOF) {
				err = errEarly
			}
			return reply{}, err
		}
	}
}

func buildRequest(u *url.URL, body []byte, absolute bool) []byte {
	out := make([]byte, 0, 512)
	if body != nil {
		out = append(out, "POST "...)
	} else {
		out = append(out, "GET "...)
	}
	if absolute {
		out = append(append(append(out, u.Scheme...), "://"...), u.Host...)
	}
	out = append(append(out, u.RequestURI()...), " HTTP/1.1\r\nHost: "...)
	out = append(append(out, u.Host...), "\r\nUser-Agent: oops-monitor/"+version+" (go)\r\nAccept: */*\r\nConnection: close\r\n"...)
	if body != nil {
		out = append(out, "Content-Type: application/json\r\nContent-Length: "...)
		out = strconv.AppendInt(out, int64(len(body)), 10)
		out = append(out, "\r\n"...)
	}
	return append(append(out, "\r\n"...), body...)
}

func once(ctx context.Context, u *url.URL, body []byte) (reply, error) {
	proxy, err := proxyFor(u)
	if err != nil {
		return reply{}, err
	}
	to := u
	if proxy != nil {
		to = proxy
	}
	var dialer net.Dialer
	conn, err := dialer.DialContext(ctx, "tcp", endpoint(to))
	if err != nil {
		return reply{}, err
	}
	defer conn.Close()
	if deadline, ok := ctx.Deadline(); ok {
		_ = conn.SetDeadline(deadline)
	}
	if u.Scheme == "http" {
		return exchange(conn, buildRequest(u, body, proxy != nil), false)
	}
	if proxy != nil {
		end := endpoint(u)
		got, err := exchange(conn, []byte("CONNECT "+end+" HTTP/1.1\r\nHost: "+end+"\r\n\r\n"), true)
		if err != nil {
			return reply{}, err
		}
		if got.status < 200 || got.status >= 300 {
			return reply{}, errors.New("the proxy refused the tunnel (HTTP " + strconv.Itoa(got.status) + ")")
		}
	}
	return exchange(tls.Client(conn, &tls.Config{ServerName: u.Hostname()}), buildRequest(u, body, false), false)
}

func check(ctx context.Context, raw string) (reply, error) {
	u, err := parseTarget(raw)
	if err != nil {
		return reply{}, err
	}
	for range 11 {
		got, err := once(ctx, u, nil)
		if err != nil {
			return reply{}, err
		}
		switch got.status {
		case 301, 302, 303, 307, 308:
		default:
			return got, nil
		}
		if got.location == "" {
			return got, nil
		}
		next, err := u.Parse(got.location)
		if err != nil {
			return reply{}, err
		}
		if u, err = parseTarget(next.String()); err != nil {
			return reply{}, err
		}
	}
	return reply{}, errors.New("stopped after 10 redirects")
}
