package cli

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

type photonProject struct {
	Assigned  *string `json:"assignedNumber"`
	ID        string  `json:"projectId"`
	Secret    string  `json:"projectSecret"`
	Session   string  `json:"session"`
	Recipient string  `json:"recipient"`
}

var (
	internationalNumber = regexp.MustCompile(`^\+[1-9][0-9]{7,14}$`)
	phonePunctuation    = regexp.MustCompile(`[^+0-9]`)
)

func (p photonProject) valid() bool {
	return p.ID != "" && p.Secret != "" && p.Session != "" && internationalNumber.MatchString(p.Recipient) && (p.Assigned == nil || internationalNumber.MatchString(*p.Assigned))
}

func readPhoton(home string) (photonProject, error) {
	var p photonProject
	path := filepath.Join(home, "photon.json")
	st, err := os.Lstat(path)
	if err != nil {
		return p, err
	}
	if !st.Mode().IsRegular() || st.Mode().Perm()&0o077 != 0 || st.Size() > 65536 {
		return p, errors.New("invalid Photon pairing file")
	}
	f, err := os.Open(path) //nolint:gosec // G304: path is home/photon.json verified via Lstat
	if err != nil {
		return p, err
	}
	defer func() { _ = f.Close() }()
	current, err := f.Stat()
	if err != nil {
		return p, err
	}
	if !os.SameFile(current, st) || current.Mode().Perm()&0o077 != 0 {
		return p, errors.New("invalid Photon pairing file")
	}
	data, err := io.ReadAll(io.LimitReader(f, 65537))
	if len(data) > 65536 {
		return p, errors.New("saved Photon pairing exceeds the size limit")
	}
	if err != nil {
		return p, err
	}
	var fields map[string]json.RawMessage
	if json.Unmarshal(data, &fields) != nil || fields["assignedNumber"] == nil || json.Unmarshal(data, &p) != nil || !p.valid() {
		return p, errors.New("invalid Photon pairing")
	}
	return p, nil
}

func (p photonProject) save(home string) error {
	data, err := json.Marshal(p) //nolint:gosec // G117: persists project credentials to a 0600 file in Albedo home
	if err != nil || !p.valid() || len(data)+1 > 65536 {
		return errors.New("invalid Photon pairing")
	}
	if err = os.MkdirAll(home, 0o700); err != nil {
		return err
	}
	f, err := os.CreateTemp(home, ".photon-*.json")
	if err != nil {
		return err
	}
	defer func() { _ = os.Remove(f.Name()) }()
	_, err = f.Write(append(data, '\n'))
	closeErr := f.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	return os.Rename(f.Name(), filepath.Join(home, "photon.json"))
}

func photonHost(variable, fallback string) string {
	if v := os.Getenv(variable); v != "" {
		return v
	}
	return fallback
}

func dashboard() string { return photonHost("PHOTON_DASHBOARD_HOST", "https://app.photon.codes") }
func spectrum() string  { return photonHost("PHOTON_SPECTRUM_HOST", "https://spectrum.photon.codes") }

type photonResponse struct {
	header http.Header
	data   any
	status int
}

func (r photonResponse) payload() (any, error) {
	if r.status < 200 || r.status >= 300 || r.data == nil {
		return nil, fmt.Errorf("request to Photon failed (HTTP %d)", r.status)
	}
	if obj, ok := r.data.(map[string]any); ok {
		if obj["succeed"] == false || obj["error"] != nil && obj["error"] != "" {
			return nil, fmt.Errorf("request to Photon failed (HTTP %d)", r.status)
		}
		if obj["data"] != nil {
			return obj["data"], nil
		}
	}
	return r.data, nil
}

func photonRequest(ctx context.Context, host, path, auth string, body any) (photonResponse, error) {
	var result photonResponse
	u, err := url.Parse(host)
	if err != nil || u.Host == "" || u.User != nil {
		return result, errors.New("invalid Photon API host")
	}
	h := u.Hostname()
	localHTTP := u.Scheme == "http" && (h == "127.0.0.1" || h == "::1" || h == "localhost")
	if u.Scheme != "https" && !localHTTP {
		return result, errors.New("use HTTPS for the Photon API")
	}
	method := "GET"
	var buf bytes.Buffer
	if body != nil {
		method = "POST"
		if err = json.NewEncoder(&buf).Encode(body); err != nil {
			return result, err
		}
	}
	req, err := http.NewRequestWithContext(ctx, method, u.Scheme+"://"+u.Host+path, &buf)
	if err != nil {
		return result, err
	}
	if auth != "" {
		req.Header.Set("Authorization", auth)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	client := http.Client{Timeout: 10 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	resp, err := client.Do(req)
	if err != nil {
		return result, errors.New("unable to reach Photon API")
	}
	defer func() { _ = resp.Body.Close() }()
	result.status = resp.StatusCode
	result.header = resp.Header
	_ = json.NewDecoder(io.LimitReader(resp.Body, 8<<20)).Decode(&result.data)
	return result, nil
}

func photonJSON(ctx context.Context, host, path, auth string, body any) (any, error) {
	r, err := photonRequest(ctx, host, path, auth, body)
	if err != nil {
		return nil, err
	}
	return r.payload()
}

func object(value any) map[string]any { obj, _ := value.(map[string]any); return obj }
func photonString(value any) string   { s, _ := value.(string); return s }
func items(value any, keys ...string) ([]any, bool) {
	if a, ok := value.([]any); ok {
		return a, true
	}
	for _, k := range keys {
		if a, ok := object(value)[k].([]any); ok {
			return a, true
		}
	}
	return nil, false
}

func opted(user map[string]any) bool {
	switch v := object(user["meta"])["opt_in"].(type) {
	case nil:
		return false
	case bool:
		return v
	case float64:
		return v != 0
	case string:
		return v != ""
	default:
		return true
	}
}

func (p photonProject) user(ctx context.Context, create bool) (map[string]any, error) {
	auth := "Basic " + base64.StdEncoding.EncodeToString([]byte(p.ID+":"+p.Secret))
	path := "/projects/" + url.PathEscape(p.ID) + "/users/"
	value, err := photonJSON(ctx, spectrum(), path, auth, nil)
	if err != nil {
		return nil, err
	}
	users, ok := items(value, "users", "items")
	if !ok {
		return nil, errors.New("invalid Photon user list")
	}
	var match map[string]any
	for _, v := range users {
		u := object(v)
		if phonePunctuation.ReplaceAllString(photonString(u["phoneNumber"]), "") == p.Recipient {
			if opted(u) {
				return u, nil
			}
			if match == nil {
				match = u
			}
		}
	}
	if match != nil || !create {
		return match, nil
	}
	value, err = photonJSON(ctx, spectrum(), path, auth, map[string]string{"type": "shared", "phoneNumber": p.Recipient})
	if err != nil {
		return nil, err
	}
	u := object(value)
	if nested := object(u["user"]); nested != nil {
		u = nested
	}
	return u, nil
}

func (p *photonProject) public(u map[string]any) photonPairing {
	n := phonePunctuation.ReplaceAllString(photonString(u["assignedPhoneNumber"]), "")
	switch {
	case internationalNumber.MatchString(n):
		p.Assigned = &n
	case p.Assigned != nil:
		n = *p.Assigned
	default:
		n = ""
	}
	return photonPairing{Session: p.Session, Recipient: p.Recipient, AssignedNumber: n, OptedIn: opted(u)}
}

func photonStatus(ctx context.Context, home string) (photonPairing, error) {
	p, err := readPhoton(home)
	if errors.Is(err, os.ErrNotExist) {
		return photonPairing{}, errors.New("no saved Photon session; run albedo photon setup")
	}
	if err != nil {
		return photonPairing{}, err
	}
	u, err := p.user(ctx, false)
	return p.public(u), err
}

func authorizePhotonToken(ctx context.Context, host string, r photonResponse) (string, []any, error) {
	d := object(r.data)
	candidates := []any{
		d["access_token"],
		d["accessToken"],
		object(d["session"])["access_token"],
		object(d["data"])["access_token"],
		object(d["data"])["accessToken"],
		r.header.Get("set-auth-token"),
	}
	for _, candidate := range candidates {
		token := strings.TrimSpace(photonString(candidate))
		if len(token) >= 7 && strings.EqualFold(token[:7], "Bearer ") {
			token = strings.TrimSpace(token[7:])
		}
		if token == "" {
			continue
		}
		auth := "Bearer " + token
		session, err := photonJSON(ctx, host, "/api/auth/get-session", auth, nil)
		if err != nil || len(object(object(session)["user"])) == 0 {
			continue
		}
		projects, err := photonJSON(ctx, host, "/api/projects/", auth, nil)
		if err != nil {
			continue
		}
		if list, ok := items(projects, "projects", "items"); ok {
			return auth, list, nil
		}
	}
	return "", nil, errors.New("device login returned no token authorized to manage projects")
}

func photonLogin(ctx context.Context, out io.Writer) (string, []any, error) {
	host := dashboard()
	value, err := photonJSON(ctx, host, "/api/auth/device/code", "", map[string]string{"client_id": "photon-cli", "scope": "openid profile email"})
	if err != nil {
		return "", nil, err
	}
	code := object(value)
	link := photonString(code["verification_uri_complete"])
	if link == "" {
		link = photonString(code["verification_uri"])
	}
	u, err := url.Parse(link)
	expected, _ := url.Parse(host)
	if err != nil || u.Scheme != expected.Scheme || !strings.EqualFold(u.Host, expected.Host) || u.User != nil || photonString(code["device_code"]) == "" || photonString(code["user_code"]) == "" {
		return "", nil, errors.New("invalid Photon device login")
	}
	if _, err = fmt.Fprintf(out, "Open %s and approve code %s.\n", link, code["user_code"]); err != nil {
		return "", nil, err
	}
	seconds, _ := code["expires_in"].(float64)
	if seconds <= 0 {
		seconds = 300
	}
	deadline := time.Now().Add(time.Duration(seconds) * time.Second)
	seconds, _ = code["interval"].(float64)
	if seconds == 0 {
		seconds = 5
	}
	interval := time.Duration(max(1, seconds)) * time.Second
	for time.Now().Add(interval).Before(deadline) {
		select {
		case <-ctx.Done():
			return "", nil, ctx.Err()
		case <-time.After(interval):
		}
		r, err := photonRequest(ctx, host, "/api/auth/device/token", "", map[string]any{"client_id": "photon-cli", "device_code": code["device_code"], "grant_type": "urn:ietf:params:oauth:grant-type:device_code"})
		if err != nil {
			return "", nil, err
		}
		if r.status == 429 {
			interval += 10 * time.Second
			continue
		}
		if r.status/100 != 2 {
			d := object(r.data)
			msg := d["error"]
			if msg == nil {
				msg = d["message"]
			}
			switch msg {
			case "slow_down":
				interval += 5 * time.Second
				continue
			case "authorization_pending":
				continue
			}
			return "", nil, fmt.Errorf("device approval failed (HTTP %d)", r.status)
		}
		return authorizePhotonToken(ctx, host, r)
	}
	return "", nil, errors.New("device login timed out")
}

func (p *photonProject) create(ctx context.Context, out io.Writer, home string) error {
	auth, projects, err := photonLogin(ctx, out)
	if err != nil {
		return err
	}
	for _, pr := range projects {
		if strings.EqualFold(photonString(object(pr)["name"]), "Albedo") {
			return errors.New("an Albedo project exists; supply its PHOTON_PROJECT_ID and PHOTON_PROJECT_SECRET")
		}
	}
	data, err := photonJSON(ctx, dashboard(), "/api/projects", auth, map[string]any{"name": "Albedo", "location": "United States", "template": false, "observability": false})
	if err != nil {
		return err
	}
	p.ID = photonString(object(data)["id"])
	if p.ID == "" {
		return errors.New("missing project ID in Photon response")
	}
	secret, err := photonJSON(ctx, dashboard(), "/api/projects/"+url.PathEscape(p.ID)+"/regenerate-secret", auth, map[string]string{})
	if err != nil {
		return err
	}
	p.Secret = photonString(object(secret)["projectSecret"])
	return p.save(home)
}

func pairPhoton(ctx context.Context, out io.Writer, home, session, phone, envFile string) (photonPairing, error) {
	var previous photonProject
	id, secret := os.Getenv("PHOTON_PROJECT_ID"), os.Getenv("PHOTON_PROJECT_SECRET")
	if envFile != "" {
		data, err := os.ReadFile(envFile) //nolint:gosec // G304: user-supplied --env-file credential file
		if err != nil {
			return photonPairing{}, err
		}
		vars := map[string]string{}
		lines := strings.Split(string(data), "\n")
		for index := 0; index < len(lines); index++ {
			line := lines[index]
			k, v, ok := strings.Cut(strings.TrimPrefix(strings.TrimSpace(line), "export "), "=")
			if !ok {
				continue
			}
			v = strings.TrimSpace(v)
			if len(v) > 0 && strings.ContainsRune("\"'`", rune(v[0])) {
				i := strings.IndexByte(v[1:], v[0])
				for i < 0 && index+1 < len(lines) {
					index++
					v += "\n" + lines[index]
					i = strings.IndexByte(v[1:], v[0])
				}
				if i < 0 {
					return photonPairing{}, errors.New("invalid quoted Photon credential")
				}
				v = v[1 : i+1]
			} else {
				v, _, _ = strings.Cut(v, "#")
				v = strings.TrimSpace(v)
			}
			vars[strings.TrimSpace(k)] = v
		}
		id, secret = vars["PHOTON_PROJECT_ID"], vars["PHOTON_PROJECT_SECRET"]
		if id == "" || secret == "" {
			return photonPairing{}, errors.New("credentials file must contain PHOTON_PROJECT_ID and PHOTON_PROJECT_SECRET")
		}
	} else {
		var err error
		previous, err = readPhoton(home)
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			return photonPairing{}, err
		}
		if (id == "") != (secret == "") {
			return photonPairing{}, errors.New("configure both PHOTON_PROJECT_ID and PHOTON_PROJECT_SECRET")
		}
		if id == "" {
			id, secret = previous.ID, previous.Secret
		}
	}
	p := photonProject{Session: session, Recipient: phone, ID: id, Secret: secret}
	if previous.ID == id && previous.Recipient == phone {
		p.Assigned = previous.Assigned
	}
	if p.ID == "" {
		if err := p.create(ctx, out, home); err != nil {
			return photonPairing{}, err
		}
	}
	u, err := p.user(ctx, envFile == "")
	if err != nil {
		return photonPairing{}, err
	}
	pair := p.public(u)
	if envFile != "" && (u == nil || p.Assigned == nil) {
		return photonPairing{}, errors.New("this phone has no assigned iMessage number in the Photon project")
	}
	return pair, p.save(home)
}
