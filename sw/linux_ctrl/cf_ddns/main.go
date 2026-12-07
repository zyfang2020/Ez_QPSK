// Zero-dependency static ARMv7 Cloudflare DDNS updater for ALINX AX7020 Ez_QPSK.
// Embeds standard system CA bundle (cacert.pem) so HTTPS works on minimal initramfs without /etc/ssl/certs.
package main

import (
	"bytes"
	"crypto/tls"
	"crypto/x509"
	_ "embed"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"
)

//go:embed cacert.pem
var caBundlePEM []byte

type cfError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

type cfResp struct {
	Success bool            `json:"success"`
	Errors  []cfError       `json:"errors"`
	Result  json.RawMessage `json:"result"`
}

type cfZone struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}

type cfRecord struct {
	ID      string `json:"id"`
	Type    string `json:"type"`
	Name    string `json:"name"`
	Content string `json:"content"`
	TTL     int    `json:"ttl"`
	Proxied bool   `json:"proxied"`
}

type outResult struct {
	OK      bool   `json:"ok"`
	Action  string `json:"action,omitempty"`
	Record  string `json:"record,omitempty"`
	IP      string `json:"ip,omitempty"`
	ZoneID  string `json:"zone_id,omitempty"`
	Message string `json:"msg"`
}

func emit(res outResult) {
	b, _ := json.Marshal(res)
	fmt.Println(string(b))
	if !res.OK {
		os.Exit(1)
	}
	os.Exit(0)
}

func newHTTPClient(timeout time.Duration) (*http.Client, error) {
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(caBundlePEM) {
		return nil, fmt.Errorf("failed to parse embedded CA bundle")
	}
	tr := &http.Transport{
		TLSClientConfig: &tls.Config{
			RootCAs:    pool,
			MinVersion: tls.VersionTLS12,
		},
		DisableKeepAlives: true,
	}
	return &http.Client{Transport: tr, Timeout: timeout}, nil
}

func cfAPI(client *http.Client, method, endpoint, token string, body any) (*cfResp, error) {
	var rdr io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			return nil, err
		}
		rdr = bytes.NewReader(raw)
	}
	req, err := http.NewRequest(method, "https://api.cloudflare.com/client/v4"+endpoint, rdr)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("User-Agent", "EzQPSK-AX7020-DDNS/1.0")

	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	raw, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return nil, err
	}
	var out cfResp
	if err := json.Unmarshal(raw, &out); err != nil {
		return nil, fmt.Errorf("HTTP %d invalid JSON: %s", resp.StatusCode, strings.TrimSpace(string(raw)))
	}
	if !out.Success {
		if len(out.Errors) > 0 {
			return &out, fmt.Errorf("CF error %d: %s", out.Errors[0].Code, out.Errors[0].Message)
		}
		return &out, fmt.Errorf("CF API failed (HTTP %d)", resp.StatusCode)
	}
	return &out, nil
}

func resolveZoneID(client *http.Client, token, recordName string) (string, error) {
	parts := strings.Split(strings.TrimSuffix(strings.ToLower(recordName), "."), ".")
	if len(parts) < 2 {
		return "", fmt.Errorf("invalid domain name: %s", recordName)
	}
	// Try parent domains from most specific (a.b.c) up to root (b.c)
	for i := 0; i <= len(parts)-2; i++ {
		cand := strings.Join(parts[i:], ".")
		ep := "/zones?name=" + url.QueryEscape(cand) + "&status=active"
		resp, err := cfAPI(client, "GET", ep, token, nil)
		if err != nil {
			return "", err
		}
		var zones []cfZone
		if err := json.Unmarshal(resp.Result, &zones); err == nil && len(zones) > 0 {
			return zones[0].ID, nil
		}
	}
	return "", fmt.Errorf("no active Cloudflare zone matched '%s' (check API Token Zone:Read permission or specify zone_id)", recordName)
}

func main() {
	token := flag.String("token", "", "Cloudflare API Token (Zone:DNS:Edit)")
	zoneID := flag.String("zone", "", "Cloudflare Zone ID (optional, auto-resolved from record if empty)")
	record := flag.String("record", "", "Full DNS record name, e.g. ezqpsk.example.com")
	ip := flag.String("ip", "", "IPv4 address to set in A record")
	ttl := flag.Int("ttl", 60, "DNS TTL in seconds (1=Auto, or 60..86400)")
	proxied := flag.Bool("proxied", false, "Cloudflare proxy (must be false for LAN/private IPs)")
	timeoutSec := flag.Int("timeout", 15, "HTTP timeout seconds")
	flag.Parse()

	tok := strings.TrimSpace(*token)
	if tok == "" {
		tok = strings.TrimSpace(os.Getenv("CF_API_TOKEN"))
	}
	rec := strings.TrimSpace(*record)
	ipStr := strings.TrimSpace(*ip)
	zid := strings.TrimSpace(*zoneID)

	if tok == "" || rec == "" || ipStr == "" {
		emit(outResult{OK: false, Message: "missing required args: -token, -record, -ip"})
	}

	client, err := newHTTPClient(time.Duration(*timeoutSec) * time.Second)
	if err != nil {
		emit(outResult{OK: false, Message: err.Error()})
	}

	if zid == "" {
		zid, err = resolveZoneID(client, tok, rec)
		if err != nil {
			emit(outResult{OK: false, Record: rec, IP: ipStr, Message: err.Error()})
		}
	}

	// Query existing A record
	qEp := fmt.Sprintf("/zones/%s/dns_records?type=A&name=%s", url.PathEscape(zid), url.QueryEscape(rec))
	resp, err := cfAPI(client, "GET", qEp, tok, nil)
	if err != nil {
		emit(outResult{OK: false, Record: rec, IP: ipStr, ZoneID: zid, Message: err.Error()})
	}
	var recs []cfRecord
	if err := json.Unmarshal(resp.Result, &recs); err != nil {
		emit(outResult{OK: false, Record: rec, IP: ipStr, ZoneID: zid, Message: err.Error()})
	}

	payload := map[string]any{
		"type":    "A",
		"name":    rec,
		"content": ipStr,
		"ttl":     *ttl,
		"proxied": *proxied,
	}

	if len(recs) > 0 {
		cur := recs[0]
		if cur.Content == ipStr && cur.Proxied == *proxied {
			emit(outResult{
				OK: true, Action: "unchanged", Record: rec, IP: ipStr, ZoneID: zid,
				Message: fmt.Sprintf("%s already points to %s", rec, ipStr),
			})
		}
		putEp := fmt.Sprintf("/zones/%s/dns_records/%s", url.PathEscape(zid), url.PathEscape(cur.ID))
		if _, err := cfAPI(client, "PUT", putEp, tok, payload); err != nil {
			emit(outResult{OK: false, Record: rec, IP: ipStr, ZoneID: zid, Message: err.Error()})
		}
		emit(outResult{
			OK: true, Action: "updated", Record: rec, IP: ipStr, ZoneID: zid,
			Message: fmt.Sprintf("Updated %s -> %s", rec, ipStr),
		})
	}

	postEp := fmt.Sprintf("/zones/%s/dns_records", url.PathEscape(zid))
	if _, err := cfAPI(client, "POST", postEp, tok, payload); err != nil {
		emit(outResult{OK: false, Record: rec, IP: ipStr, ZoneID: zid, Message: err.Error()})
	}
	emit(outResult{
		OK: true, Action: "created", Record: rec, IP: ipStr, ZoneID: zid,
		Message: fmt.Sprintf("Created %s -> %s", rec, ipStr),
	})
}
