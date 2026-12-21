package main

// The controller window is a WebView2 page served from 127.0.0.1 under a
// random path, like the host panel. The page decodes H.264 with WebCodecs
// and sends mouse, keyboard and clipboard events back over one WebSocket.

import (
	"context"
	"crypto/rand"
	_ "embed"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"sync"
	"time"

	"github.com/gorilla/websocket"
)

//go:embed viewer.html
var viewerPage []byte

//go:embed viewer.js
var viewerScript []byte

type viewerApp struct {
	cloud   *cloudClient
	save    func(viewerAccount) error
	connect func(context.Context, func(kind, message string)) (*remoteSession, error)
	local   clipboardSync

	mu      sync.Mutex
	session *remoteSession
	socket  *viewerSocket
}

func newViewerApp(a viewerAccount) *viewerApp {
	app := &viewerApp{cloud: newCloudClient(a), save: saveViewerAccount, local: systemClipboard}
	app.connect = func(ctx context.Context, notify func(kind, message string)) (*remoteSession, error) {
		return connectRemote(ctx, app.cloud, app.cloud.stunServer(), notify)
	}
	return app
}

type viewerSocket struct {
	conn *websocket.Conn
	send sync.Mutex
	done chan struct{}
}

func (v *viewerSocket) text(kind, message string) {
	b, _ := json.Marshal(map[string]string{"type": kind, "message": message})
	v.send.Lock()
	defer v.send.Unlock()
	v.conn.SetWriteDeadline(time.Now().Add(3 * time.Second))
	_ = v.conn.WriteMessage(websocket.TextMessage, b)
}

func (app *viewerApp) notify(kind, message string) {
	app.mu.Lock()
	socket := app.socket
	app.mu.Unlock()
	if socket != nil {
		socket.text(kind, message)
	}
}

func (app *viewerApp) current() *remoteSession {
	app.mu.Lock()
	defer app.mu.Unlock()
	if app.session != nil && app.session.Err() != nil {
		app.session = nil
	}
	return app.session
}

func (app *viewerApp) disconnect() {
	app.mu.Lock()
	s := app.session
	app.session = nil
	app.mu.Unlock()
	if s != nil {
		s.Close()
	}
}

func (app *viewerApp) persist() error {
	if app.save == nil {
		return nil
	}
	return app.save(app.cloud.account())
}

func (app *viewerApp) state() map[string]any {
	a := app.cloud.account()
	out := map[string]any{"signedIn": a.signedIn(), "username": a.Username, "server": a.Server, "paired": a.paired(), "computer": a.Computer}
	if s := app.current(); s != nil {
		out["connected"] = true
		out["platform"] = s.platform
		out["clipboard"] = s.clipboard
		out["route"] = s.route()
	}
	return out
}

func writeJSON(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	_ = json.NewEncoder(w).Encode(v)
}

func writeError(w http.ResponseWriter, err error) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusBadRequest)
	_ = json.NewEncoder(w).Encode(map[string]string{"error": err.Error()})
}

// serveViewer listens on loopback and returns the page URL.
func serveViewer(app *viewerApp) (string, func(), error) {
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return "", nil, err
	}
	secret := make([]byte, 18)
	if _, err = rand.Read(secret); err != nil {
		listener.Close()
		return "", nil, err
	}
	addr := listener.Addr().String()
	base := "/" + base64.RawURLEncoding.EncodeToString(secret)
	origin := "http://" + addr
	mux := http.NewServeMux()
	// Refuse DNS rebinding and cross-site requests. Only this page, under
	// its secret path, can drive the controller.
	guard := func(next http.HandlerFunc) http.HandlerFunc {
		return func(w http.ResponseWriter, r *http.Request) {
			if r.Host != addr {
				http.Error(w, "forbidden", http.StatusForbidden)
				return
			}
			if o := r.Header.Get("Origin"); o != "" && o != origin {
				http.Error(w, "forbidden", http.StatusForbidden)
				return
			}
			if r.Method == "POST" {
				r.Body = http.MaxBytesReader(w, r.Body, 64<<10)
			}
			next(w, r)
		}
	}
	decode := func(r *http.Request, v any) error {
		if json.NewDecoder(r.Body).Decode(v) != nil {
			return errInvalidInput
		}
		return nil
	}
	mux.HandleFunc("GET "+base+"/{$}", guard(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Content-Security-Policy", "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src data: 'self'; connect-src 'self' ws://"+addr+"; base-uri 'none'; form-action 'none'")
		w.Write(viewerPage)
	}))
	mux.HandleFunc("GET "+base+"/viewer.js", guard(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/javascript; charset=utf-8")
		w.Header().Set("Cache-Control", "no-store")
		w.Write(viewerScript)
	}))
	mux.HandleFunc("GET "+base+"/state", guard(func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, app.state())
	}))
	mux.HandleFunc("POST "+base+"/login", guard(func(w http.ResponseWriter, r *http.Request) {
		var body struct{ Server, Username, Password string }
		if err := decode(r, &body); err != nil {
			writeError(w, err)
			return
		}
		app.disconnect()
		if err := app.cloud.login(r.Context(), body.Server, body.Username, body.Password); err != nil {
			writeError(w, err)
			return
		}
		if err := app.persist(); err != nil {
			writeError(w, err)
			return
		}
		writeJSON(w, app.state())
	}))
	mux.HandleFunc("POST "+base+"/pair", guard(func(w http.ResponseWriter, r *http.Request) {
		var body struct{ Link string }
		if err := decode(r, &body); err != nil {
			writeError(w, err)
			return
		}
		app.disconnect()
		if err := app.cloud.pair(r.Context(), body.Link); err != nil {
			writeError(w, err)
			return
		}
		if err := app.persist(); err != nil {
			writeError(w, err)
			return
		}
		writeJSON(w, app.state())
	}))
	mux.HandleFunc("POST "+base+"/logout", guard(func(w http.ResponseWriter, r *http.Request) {
		app.disconnect()
		app.cloud.update(func(a *viewerAccount) { *a = viewerAccount{Server: a.Server} })
		if err := app.persist(); err != nil {
			writeError(w, err)
			return
		}
		writeJSON(w, app.state())
	}))
	mux.HandleFunc("POST "+base+"/unpair", guard(func(w http.ResponseWriter, r *http.Request) {
		app.disconnect()
		app.cloud.update(func(a *viewerAccount) { a.Device, a.Key, a.Computer = "", nil, "" })
		if err := app.persist(); err != nil {
			writeError(w, err)
			return
		}
		writeJSON(w, app.state())
	}))
	mux.HandleFunc("POST "+base+"/connect", guard(func(w http.ResponseWriter, r *http.Request) {
		app.disconnect()
		ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
		defer cancel()
		s, err := app.connect(ctx, app.notify)
		if err != nil {
			writeError(w, err)
			return
		}
		app.mu.Lock()
		old := app.session
		app.session = s
		app.mu.Unlock()
		if old != nil {
			old.Close()
		}
		if s.computer != "" {
			app.cloud.update(func(a *viewerAccount) { a.Computer = s.computer })
			_ = app.persist()
		}
		list, err := s.windows()
		if err != nil {
			writeError(w, err)
			return
		}
		state := app.state()
		state["windows"] = list
		writeJSON(w, state)
	}))
	mux.HandleFunc("GET "+base+"/windows", guard(func(w http.ResponseWriter, r *http.Request) {
		s := app.current()
		if s == nil {
			writeError(w, errors.New("尚未连接。"))
			return
		}
		list, err := s.windows()
		if err != nil {
			writeError(w, err)
			return
		}
		writeJSON(w, map[string]any{"windows": list})
	}))
	mux.HandleFunc("POST "+base+"/disconnect", guard(func(w http.ResponseWriter, r *http.Request) {
		app.disconnect()
		writeJSON(w, app.state())
	}))
	upgrader := websocket.Upgrader{CheckOrigin: func(r *http.Request) bool { return r.Header.Get("Origin") == origin }}
	mux.HandleFunc("GET "+base+"/ws", guard(func(w http.ResponseWriter, r *http.Request) {
		conn, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			return
		}
		app.serveSocket(conn)
	}))
	server := &http.Server{Handler: mux, ReadHeaderTimeout: 5 * time.Second}
	go server.Serve(listener)
	stop := func() {
		app.disconnect()
		server.Close()
	}
	return origin + base + "/", stop, nil
}

// serveSocket owns one page connection. A newer page replaces it.
func (app *viewerApp) serveSocket(conn *websocket.Conn) {
	socket := &viewerSocket{conn: conn, done: make(chan struct{})}
	conn.SetReadLimit(64 << 10)
	app.mu.Lock()
	old := app.socket
	app.socket = socket
	app.mu.Unlock()
	if old != nil {
		old.conn.Close()
	}
	defer func() {
		close(socket.done)
		app.mu.Lock()
		if app.socket == socket {
			app.socket = nil
		}
		app.mu.Unlock()
		conn.Close()
	}()

	inputs := make(chan viewerInput, 256)
	defer close(inputs)
	syncOn := true
	var syncMu sync.Mutex
	// One worker preserves input order; video has its own writer.
	go func() {
		for ev := range inputs {
			s := app.current()
			if s == nil {
				continue
			}
			if ev.T == "move" && len(inputs) > 4 {
				continue // Coalesce hover samples when the link is busy.
			}
			syncMu.Lock()
			on := syncOn
			syncMu.Unlock()
			message, err := s.apply(ev, on, app.local)
			if err != nil {
				socket.text("error", err.Error())
			} else if message != "" {
				socket.text("notice", message)
			}
		}
	}()
	var stopVideo chan struct{}
	defer func() {
		if stopVideo != nil {
			close(stopVideo)
		}
	}()

	for {
		_, raw, err := conn.ReadMessage()
		if err != nil {
			return
		}
		var msg struct {
			viewerInput
			Target  string `json:"target"`
			Quality string `json:"quality"`
			On      bool   `json:"on"`
		}
		if json.Unmarshal(raw, &msg) != nil {
			continue
		}
		switch msg.T {
		case "open":
			s := app.current()
			if s == nil {
				socket.text("ended", "连接已断开，请重新连接。")
				continue
			}
			if stopVideo != nil {
				close(stopVideo)
			}
			stopVideo = make(chan struct{})
			// Drop frames from the previous selection before switching.
			for drained := false; !drained; {
				select {
				case <-s.frames:
				default:
					drained = true
				}
			}
			if err := s.open(msg.Target, msg.Quality); err != nil {
				socket.text("error", err.Error())
				continue
			}
			go socket.pumpVideo(s, stopVideo)
		case "sync":
			syncMu.Lock()
			syncOn = msg.On
			syncMu.Unlock()
		default:
			select {
			case inputs <- msg.viewerInput:
			default:
				socket.text("error", "操作太快，部分输入已丢弃。")
			}
		}
	}
}

// Binary message: one flag byte (bit 0 = key frame), then Annex B.
func (v *viewerSocket) pumpVideo(s *remoteSession, stop <-chan struct{}) {
	for {
		select {
		case <-stop:
			return
		case <-v.done:
			return
		case <-s.ctx.Done():
			return
		case f := <-s.frames:
			msg := make([]byte, 1+len(f.data))
			if f.key {
				msg[0] = 1
			}
			copy(msg[1:], f.data)
			v.send.Lock()
			v.conn.SetWriteDeadline(time.Now().Add(3 * time.Second))
			err := v.conn.WriteMessage(websocket.BinaryMessage, msg)
			v.send.Unlock()
			if err != nil {
				return
			}
		}
	}
}
