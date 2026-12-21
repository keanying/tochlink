package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"strings"
	"sync"
	"testing"
	"time"
)

// viewerTestDesktop records every gesture and replays testdata/avc.flv.
type viewerTestDesktop struct {
	mu       sync.Mutex
	video    []byte
	gestures []string
	clip     string
}

func (d *viewerTestDesktop) windows() []windowTarget {
	return []windowTarget{{ID: "desktop", App: "整个屏幕", Title: "桌面"}, {ID: "test", App: "Test", Title: "Test window"}}
}
func (d *viewerTestDesktop) captureWindow(id string) ([]byte, screenContext, string, error) {
	return d.capture()
}
func (d *viewerTestDesktop) capture() ([]byte, screenContext, string, error) {
	return []byte("screen"), screenContext{width: 640, height: 480, window: 1, at: time.Now()}, "Test window", nil
}
func (d *viewerTestDesktop) control(g map[string]json.RawMessage, c screenContext) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	for name, raw := range g {
		d.gestures = append(d.gestures, name+" "+string(raw))
		var v single
		_ = json.Unmarshal(raw, &v)
		switch {
		case name == "manualKey" && (v.Value == "⌃|c" || v.Value == "⌘|c"):
			d.clip = "remote text"
		case name == "manualText" && v.Value == "refuse":
			return errors.New("此处不接受输入。")
		case name == "click":
			if x, y, _, err := coordinates(raw, c, 10); err != nil || x != 319 || y != 239 {
				return errors.New("bad click")
			}
		}
	}
	return nil
}
func (d *viewerTestDesktop) videoReady() bool { return true }
func (d *viewerTestDesktop) runVideo(ctx context.Context, target string, push func(screenContext, []byte, [][]byte) error) error {
	for ctx.Err() == nil {
		err := decodeFLV(bytes.NewReader(d.video), func(b []byte, sets [][]byte) error {
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(15 * time.Millisecond):
			}
			return push(screenContext{width: 640, height: 480, window: 1, at: time.Now(), title: target}, b, sets)
		})
		if err != io.EOF {
			return err
		}
	}
	return ctx.Err()
}
func (d *viewerTestDesktop) clipboardText() (string, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.clip, nil
}
func (d *viewerTestDesktop) setClipboardText(s string) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.clip = s
	return nil
}
func (d *viewerTestDesktop) recorded() []string {
	d.mu.Lock()
	defer d.mu.Unlock()
	return append([]string{}, d.gestures...)
}

// waitGesture waits for a recorded gesture containing every part.
func (d *viewerTestDesktop) waitGesture(t *testing.T, parts ...string) {
	t.Helper()
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		for _, g := range d.recorded() {
			ok := true
			for _, p := range parts {
				ok = ok && strings.Contains(g, p)
			}
			if ok {
				return
			}
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("missing gesture %q in %q", parts, d.recorded())
}

// hostSignaler stands in for the gateway: it dispatches exactly like a
// decrypted cloud call on the host.
type hostSignaler struct {
	h *host
	s *peerSession
}

func (x *hostSignaler) call(ctx context.Context, req map[string]any) (map[string]json.RawMessage, error) {
	raw, err := json.Marshal(req)
	if err != nil {
		return nil, err
	}
	var m map[string]json.RawMessage
	if err = json.Unmarshal(raw, &m); err != nil {
		return nil, err
	}
	result, err := profile{Server: "https://127.0.0.1"}.execute(ctx, x.h, x.s, m)
	if err != nil {
		return nil, err
	}
	b, err := json.Marshal(result)
	if err != nil {
		return nil, err
	}
	return replyState(b)
}

type memoryClipboard struct {
	mu   sync.Mutex
	text string
}

func (m *memoryClipboard) sync() clipboardSync {
	return clipboardSync{
		read:  func() (string, error) { m.mu.Lock(); defer m.mu.Unlock(); return m.text, nil },
		write: func(s string) error { m.mu.Lock(); defer m.mu.Unlock(); m.text = s; return nil },
	}
}

func startViewerHost(t *testing.T) (*viewerTestDesktop, *host, *peerSession) {
	t.Helper()
	source, err := os.ReadFile("testdata/avc.flv")
	if err != nil {
		t.Fatal(err)
	}
	d := &viewerTestDesktop{video: source}
	h := newHost(d)
	ps := new(peerSession)
	t.Cleanup(ps.stop)
	return d, h, ps
}

func nextFrame(t *testing.T, s *remoteSession) viewerFrame {
	t.Helper()
	select {
	case f := <-s.frames:
		return f
	case <-time.After(6 * time.Second):
		t.Fatal("no video frame")
	}
	return viewerFrame{}
}

func TestViewerControlsHost(t *testing.T) {
	d, h, ps := startViewerHost(t)
	notes := make(chan string, 32)
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	s, err := connectRemote(ctx, &hostSignaler{h, ps}, "", func(kind, message string) { notes <- kind + ":" + message })
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	if !s.clipboard || !s.input || !s.rpc.Load() || s.platform != "windows" {
		t.Fatalf("capabilities clipboard=%v input=%v rpc=%v platform=%q", s.clipboard, s.input, s.rpc.Load(), s.platform)
	}
	list, err := s.windows()
	if err != nil || len(list) != 2 || list[1].ID != "test" {
		t.Fatal("relay window list", list, err)
	}
	if _, err = s.apply(viewerInput{T: "click", X: .5, Y: .5}, true, systemClipboard); err == nil {
		t.Fatal("input accepted before any frame")
	}
	if err = s.open("test", "auto"); err != nil {
		t.Fatal(err)
	}
	first := nextFrame(t, s)
	if !first.key || first.target != "test" || !bytes.HasPrefix(first.data, []byte{0, 0, 0, 1}) {
		t.Fatalf("first frame key=%v target=%q", first.key, first.target)
	}
	if _, key := annexB(nil); key {
		t.Fatal("empty unit is not a key frame")
	}
	// Once streaming, the list comes over the direct request channel.
	if list, err = s.windows(); err != nil || len(list) != 2 {
		t.Fatal("direct window list", err)
	}

	local := &memoryClipboard{}
	steps := []struct {
		ev   viewerInput
		want []string
	}{
		{viewerInput{T: "click", X: .5, Y: .5}, []string{"click"}},
		{viewerInput{T: "click", X: .25, Y: .75, Button: 2}, []string{"secondaryClick", `"_0":0.25`}},
		{viewerInput{T: "move", X: .1, Y: .2}, []string{"pointerMove", `"_1":0.2`}},
		{viewerInput{T: "text", Text: "中文 ok"}, []string{"manualText", "中文 ok"}},
		{viewerInput{T: "key", Key: "t", Mods: []string{"shift", "ctrl"}}, []string{"manualKey", "⌃|⇧|t"}},
		{viewerInput{T: "key", Key: "↩"}, []string{"manualKey", `"↩"`}},
		{viewerInput{T: "wheel", X: .5, Y: .5, Notches: -30}, []string{"scroll", `"_2":-10`}},
		{viewerInput{T: "dragStart", X: .3, Y: .3}, []string{"padRelative", "dragDown"}},
		{viewerInput{T: "dragMove", DX: .1, DY: -.05}, []string{"padRelative", "dragMove", `"_1":0.1`}},
		{viewerInput{T: "dragEnd"}, []string{"padRelative", "dragUp"}},
	}
	for _, step := range steps {
		if _, err = s.apply(step.ev, true, local.sync()); err != nil {
			t.Fatal(step.ev.T, err)
		}
		d.waitGesture(t, step.want...)
	}

	// Copy on the remote computer lands in this computer's clipboard.
	message, err := s.apply(viewerInput{T: "copy", Key: "c", Mods: []string{"ctrl"}}, true, local.sync())
	if err != nil || message == "" || local.text != "remote text" {
		t.Fatalf("copy: %q %v local=%q", message, err, local.text)
	}
	// Paste sends this computer's text first.
	local.text = "来自控制端\n第二行"
	if _, err = s.apply(viewerInput{T: "paste", Key: "v", Mods: []string{"ctrl"}}, true, local.sync()); err != nil {
		t.Fatal("paste", err)
	}
	d.waitGesture(t, "manualKey", "⌃|v")
	if text, _ := d.clipboardText(); text != "来自控制端\n第二行" {
		t.Fatalf("remote clipboard %q", text)
	}
	// Without sync, paste only presses the keys.
	local.text = "not sent"
	if _, err = s.apply(viewerInput{T: "paste", Key: "v", Mods: []string{"ctrl"}}, false, local.sync()); err != nil {
		t.Fatal(err)
	}
	if text, _ := d.clipboardText(); text != "来自控制端\n第二行" {
		t.Fatal("clipboard changed with sync off")
	}
	if _, err = s.apply(viewerInput{T: "pullClipboard"}, true, local.sync()); err != nil || local.text != "来自控制端\n第二行" {
		t.Fatal("pull", err, local.text)
	}

	// A host refusal reaches the page asynchronously.
	if _, err = s.apply(viewerInput{T: "text", Text: "refuse"}, true, local.sync()); err != nil {
		t.Fatal(err)
	}
	select {
	case n := <-notes:
		if n != "receipt:此处不接受输入。" {
			t.Fatal("unexpected note", n)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("refusal not reported")
	}
	for _, bad := range []viewerInput{{T: "click", X: 2, Y: 0}, {T: "key", Key: "Return"}, {T: "text"}, {T: "nope"}} {
		if _, err = s.apply(bad, true, local.sync()); err == nil {
			t.Fatal("accepted invalid input", bad)
		}
	}

	// Switching windows needs no second offer; stale frames are filtered.
	if err = s.open("desktop", "smooth"); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(5 * time.Second)
	for f := nextFrame(t, s); f.target != "desktop"; f = nextFrame(t, s) {
		if time.Now().After(deadline) {
			t.Fatal("no frame for the new window")
		}
	}
	if err = s.open("desktop", "8k"); err == nil {
		t.Fatal("accepted unknown quality")
	}

	s.Close()
	for i := 0; i < 200; i++ {
		ps.Lock()
		gone := ps.p == nil
		ps.Unlock()
		if gone {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatal("host kept the closed session")
}

func TestHostKeyMapping(t *testing.T) {
	for _, c := range []struct {
		platform, key string
		mods          []string
		want          string
	}{
		{"windows", "c", []string{"ctrl"}, "⌃|c"},
		{"windows", "d", []string{"meta"}, "Win|d"},
		{"windows", "Tab", []string{"shift", "alt"}, "⌥|⇧|Tab"},
		{"macos", "c", []string{"ctrl"}, "⌘|c"},
		{"macos", "space", []string{"meta"}, "⌃|space"},
		{"windows", "PgDn", nil, "PgDn"},
		{"windows", "F12", nil, "F12"},
	} {
		got, err := hostKey(c.platform, c.key, c.mods)
		if err != nil || got != c.want {
			t.Errorf("%s %s %v: %q %v", c.platform, c.key, c.mods, got, err)
		}
	}
	for _, c := range []struct {
		platform, key string
		mods          []string
	}{
		{"windows", "Enter", nil}, {"windows", "c", []string{"hyper"}}, {"windows", "c", []string{"ctrl", "ctrl"}}, {"macos", "Ins", nil}, {"windows", "F13", nil},
	} {
		if got, err := hostKey(c.platform, c.key, c.mods); err == nil {
			t.Errorf("accepted %v as %q", c, got)
		}
	}
}

func TestAnnexB(t *testing.T) {
	out, key := annexB([]byte{0, 0, 0, 2, 0x67, 1, 0, 0, 0, 1, 0x65})
	if !key || !bytes.Equal(out, []byte{0, 0, 0, 1, 0x67, 1, 0, 0, 0, 1, 0x65}) {
		t.Fatalf("%x %v", out, key)
	}
	if out, _ = annexB([]byte{0, 0, 0, 9, 1}); out != nil {
		t.Fatal("accepted truncated unit")
	}
	if _, key = annexB([]byte{0, 0, 0, 1, 0x41}); key {
		t.Fatal("delta slice marked as key")
	}
}

func TestClipboardRequestBounds(t *testing.T) {
	d := &viewerTestDesktop{}
	h := newHost(d)
	write := func(text string) object {
		raw, _ := json.Marshal(map[string]any{"_0": "write", "_1": text})
		return h.handle(map[string]json.RawMessage{"clipboard": raw})
	}
	if r := write("ok\r\n\ttab"); r["state"] == nil {
		t.Fatal(r)
	}
	if r := write(strings.Repeat("a", maxClipboardText+1)); r["rejected"] == nil {
		t.Fatal("oversized text accepted")
	}
	if r := write("a\x00b"); r["rejected"] == nil {
		t.Fatal("NUL accepted")
	}
	for _, raw := range []string{`{"_0":"read","_1":"x"}`, `{"_0":"erase"}`, `{"_0":"write"}`, `[]`} {
		if r := h.handle(map[string]json.RawMessage{"clipboard": json.RawMessage(raw)}); r["rejected"] == nil {
			t.Fatal("accepted", raw)
		}
	}
	r := h.handle(map[string]json.RawMessage{"clipboard": json.RawMessage(`{"_0":"read"}`)})
	if r["state"].(object)["_0"].(object)["clipboardText"] != "ok\r\n\ttab" {
		t.Fatal(r)
	}
	h.setAllowed(false)
	if r = h.handle(map[string]json.RawMessage{"clipboard": json.RawMessage(`{"_0":"read"}`)}); r["rejected"] == nil {
		t.Fatal("paused host served its clipboard")
	}
	// A desktop without clipboard access neither advertises nor serves it.
	plain := newHost(&testDesktop{})
	if plain.state(nil)["state"].(object)["_0"].(object)["supportsClipboard"] != nil {
		t.Fatal("advertised clipboard")
	}
	if r = plain.handle(map[string]json.RawMessage{"clipboard": json.RawMessage(`{"_0":"read"}`)}); r["rejected"] == nil {
		t.Fatal("served clipboard without support")
	}
	if !directAllowed(map[string]json.RawMessage{"clipboard": json.RawMessage(`{}`)}) {
		t.Fatal("clipboard not allowed on the direct channel")
	}
}

func TestPairingLink(t *testing.T) {
	key := bytes.Repeat([]byte{7}, 32)
	p := profile{Server: "https://gateway.test", Device: "0F8C1A2B-3C4D-4E5F-8A9B-0C1D2E3F4A5B", Key: key}
	link := p.link()
	q := link.Query()
	q.Set("claim", "secret")
	link.RawQuery = q.Encode()
	got, err := parsePairingLink(link.String())
	if err != nil || got.device != strings.ToLower(p.Device) || got.claim != "secret" || !bytes.Equal(got.key, key) || got.host != "gateway.test" {
		t.Fatal(got, err)
	}
	for _, bad := range []string{"https://x/?device=" + p.Device, "sharkode://x?device=nope#" + base64.StdEncoding.EncodeToString(key), "sharkode://x?device=" + p.Device + "#c2hvcnQ="} {
		if _, err = parsePairingLink(bad); err == nil {
			t.Fatal("accepted", bad)
		}
	}
}

// fakeGateway forwards encrypted calls to a real host profile, as the cloud
// gateway does: the host pulls the envelope and posts its sealed reply.
type fakeGateway struct {
	t       *testing.T
	host    profile
	h       *host
	peer    *peerSession
	mu      sync.Mutex
	waiting map[string]chan []byte
	claimed string
}

func (g *fakeGateway) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	w.Header().Set("Date", time.Now().UTC().Format(http.TimeFormat))
	switch {
	case r.URL.Path == "/v1/login":
		var b struct{ Username, Password string }
		json.Unmarshal(body, &b)
		if b.Password != "pw" {
			w.WriteHeader(401)
			return
		}
		writeJSON(w, map[string]string{"token": "viewer-token", "username": b.Username})
	case r.URL.Path == "/v1/enroll/claim":
		if r.Header.Get("Authorization") != "Bearer viewer-token" {
			w.WriteHeader(401)
			return
		}
		var b struct{ Device, Secret string }
		json.Unmarshal(body, &b)
		g.claimed = b.Device + "/" + b.Secret
		w.WriteHeader(204)
	case strings.HasSuffix(r.URL.Path, "/call"):
		if r.Header.Get("Authorization") != "Bearer viewer-token" || !strings.Contains(r.URL.Path, g.host.Device) || r.Header.Get("X-Sharkode-Client") == "" {
			w.WriteHeader(403)
			return
		}
		var env struct{ ID string }
		json.Unmarshal(body, &env)
		ch := make(chan []byte, 1)
		g.mu.Lock()
		g.waiting[strings.ToLower(env.ID)] = ch
		g.mu.Unlock()
		go func() {
			if err := g.host.process(context.Background(), g.h, g.peer, body, float64(time.Now().UnixMilli())/1000); err != nil {
				g.t.Log("host:", err)
			}
		}()
		select {
		case reply := <-ch:
			w.Header().Set("Content-Type", "application/json")
			w.Write(reply)
		case <-time.After(2 * time.Second):
			w.WriteHeader(504)
		}
	case strings.HasSuffix(r.URL.Path, "/reply"):
		var env struct{ ID string }
		json.Unmarshal(body, &env)
		g.mu.Lock()
		ch := g.waiting[strings.ToLower(env.ID)]
		delete(g.waiting, strings.ToLower(env.ID))
		g.mu.Unlock()
		if ch != nil {
			ch <- body
		}
		w.WriteHeader(204)
	default:
		w.WriteHeader(404)
	}
}

func TestViewerCloudCalls(t *testing.T) {
	d := &viewerTestDesktop{clip: "on the host"}
	g := &fakeGateway{t: t, h: newHost(d), peer: new(peerSession), waiting: map[string]chan []byte{}}
	defer g.peer.stop()
	server := httptest.NewServer(g)
	defer server.Close()
	key := bytes.Repeat([]byte{3}, 32)
	g.host = profile{Server: server.URL, Device: "0f8c1a2b-3c4d-4e5f-8a9b-0c1d2e3f4a5b", Key: key, Allowed: true}

	c := newCloudClient(viewerAccount{})
	if err := c.login(context.Background(), server.URL, "me@example.com", "wrong"); err == nil {
		t.Fatal("wrong password accepted")
	}
	if err := c.login(context.Background(), "http://example.com", "me@example.com", "pw"); err == nil {
		t.Fatal("plain http to a remote server accepted")
	}
	if err := c.login(context.Background(), server.URL, "me@example.com", "pw"); err != nil {
		t.Fatal(err)
	}
	link := g.host.link()
	q := link.Query()
	q.Set("claim", "claim-secret")
	link.RawQuery = q.Encode()
	if err := c.pair(context.Background(), link.String()); err != nil {
		t.Fatal(err)
	}
	if g.claimed != g.host.Device+"/claim-secret" || !c.account().paired() {
		t.Fatal("claim", g.claimed)
	}
	other := link
	other.Host = "elsewhere.test:443"
	if err := newCloudClient(c.account()).pair(context.Background(), other.String()); err == nil {
		t.Fatal("paired a link from another server")
	}

	state, err := c.call(context.Background(), map[string]any{"status": map[string]any{}})
	if err != nil || !stateBool(state, "supportsPeer") || !stateBool(state, "supportsClipboard") {
		t.Fatal(state, err)
	}
	if _, err = c.call(context.Background(), map[string]any{"clipboard": map[string]any{"_0": "write", "_1": "你好"}}); err != nil {
		t.Fatal(err)
	}
	state, err = c.call(context.Background(), map[string]any{"clipboard": map[string]any{"_0": "read"}})
	if err != nil || stateString(state, "clipboardText") != "你好" {
		t.Fatal(state, err)
	}
	var rejected remoteRejected
	if _, err = c.call(context.Background(), map[string]any{"unknown": map[string]any{}}); !errors.As(err, &rejected) {
		t.Fatal("host refusal not surfaced", err)
	}
	// A wrong key cannot produce a reply the host accepts.
	wrong := newCloudClient(c.account())
	wrong.update(func(a *viewerAccount) { a.Key = bytes.Repeat([]byte{9}, 32) })
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	if _, err = wrong.call(ctx, map[string]any{"status": map[string]any{}}); err == nil {
		t.Fatal("call with the wrong key succeeded")
	}
	expired := newCloudClient(viewerAccount{Server: server.URL})
	if _, err = expired.call(context.Background(), map[string]any{"status": map[string]any{}}); err == nil {
		t.Fatal("unpaired call succeeded")
	}
}

func TestViewerServerGuards(t *testing.T) {
	app := newViewerApp(viewerAccount{})
	app.save = nil
	page, stop, err := serveViewer(app)
	if err != nil {
		t.Fatal(err)
	}
	defer stop()
	u, _ := url.Parse(page)
	get := func(target string, header map[string]string) int {
		req, _ := http.NewRequest("GET", target, nil)
		for k, v := range header {
			req.Header.Set(k, v)
		}
		if h, ok := header["Host"]; ok {
			req.Host = h
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		return resp.StatusCode
	}
	if code := get(page, nil); code != 200 {
		t.Fatal("page", code)
	}
	if code := get(page+"viewer.js", nil); code != 200 {
		t.Fatal("script", code)
	}
	if code := get("http://"+u.Host+"/state", nil); code != 404 {
		t.Fatal("served without the secret path", code)
	}
	if code := get(page+"state", map[string]string{"Host": "evil.test"}); code != 403 {
		t.Fatal("rebinding host accepted", code)
	}
	if code := get(page+"state", map[string]string{"Origin": "http://evil.test"}); code != 403 {
		t.Fatal("foreign origin accepted", code)
	}
	resp, err := http.Post(page+"pair", "application/json", strings.NewReader(`{"link":"x"}`))
	if err != nil {
		t.Fatal(err)
	}
	var reply struct{ Error string }
	json.NewDecoder(resp.Body).Decode(&reply)
	resp.Body.Close()
	if resp.StatusCode != 400 || reply.Error == "" {
		t.Fatal("pair without sign-in", resp.StatusCode, reply)
	}
}

// Opt-in browser fixture: a real page decodes the host's H.264 and drives it.
// SHARKODE_WIN_VIEWER_FIXTURE names a directory; the driver reads "url",
// interacts, then creates "done".
func TestViewerBrowserFixture(t *testing.T) {
	dir := os.Getenv("SHARKODE_WIN_VIEWER_FIXTURE")
	if dir == "" {
		t.Skip("browser integration fixture")
	}
	d, h, ps := startViewerHost(t)
	local := &memoryClipboard{text: "本机文字"}
	app := newViewerApp(viewerAccount{Server: "https://127.0.0.1", Username: "tester", Token: "token", Device: uuid(), Key: bytes.Repeat([]byte{1}, 32), Computer: "测试电脑"})
	app.save = nil
	app.local = local.sync()
	app.connect = func(ctx context.Context, notify func(kind, message string)) (*remoteSession, error) {
		return connectRemote(ctx, &hostSignaler{h, ps}, "", notify)
	}
	page, stop, err := serveViewer(app)
	if err != nil {
		t.Fatal(err)
	}
	defer stop()
	if err = os.WriteFile(dir+"/url", []byte(page), 0600); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(90 * time.Second)
	for {
		if _, err := os.Stat(dir + "/done"); err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("driver did not finish")
		}
		time.Sleep(100 * time.Millisecond)
	}
	gestures := d.recorded()
	b, _ := json.MarshalIndent(gestures, "", "  ")
	os.WriteFile(dir+"/gestures.json", b, 0600)
	var typed strings.Builder
	for _, g := range gestures {
		if v, ok := strings.CutPrefix(g, "manualText "); ok {
			var text single
			json.Unmarshal([]byte(v), &text)
			typed.WriteString(text.Value)
		}
	}
	if typed.String() != "hello" {
		t.Errorf("typed %q", typed.String())
	}
	d.waitGesture(t, "click", `"_0":0.5`)
	d.waitGesture(t, "manualKey", "⌃|c")
	d.waitGesture(t, "manualKey", "⌃|v")
	d.waitGesture(t, "manualKey", "⇧|Tab")
	d.waitGesture(t, "scroll")
	d.waitGesture(t, "padRelative", "dragDown")
	d.waitGesture(t, "padRelative", "dragUp")
	if local.text != "remote text" {
		t.Errorf("local clipboard %q", local.text)
	}
	if text, _ := d.clipboardText(); text != "remote text" {
		// Ctrl+V pushed the local clipboard, which now holds the copied text.
		t.Errorf("remote clipboard %q", text)
	}
}
