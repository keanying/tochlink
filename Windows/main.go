// Sharkode Host for Windows. The local owner explicitly starts a desktop sharing session.
package main

import (
	"bytes"
	"context"
	"crypto/rand"
	_ "embed"
	"encoding/base64"
	"encoding/json"
	"flag"
	"fmt"
	"html/template"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"runtime"
	"sharkode/peer"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

var releaseBuild string
var releaseVersion string

func uuid() string {
	var b [16]byte
	rand.Read(b[:])
	b[6] = b[6]&15 | 64
	b[8] = b[8]&63 | 128
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[:4], b[4:6], b[6:8], b[8:10], b[10:])
}

//go:embed Mark.png
var brandMark []byte

//go:embed Wordmark.png
var wordmark []byte

//go:embed scene.html
var oceanPage []byte

//go:embed panel.html
var page string

//go:embed panel.js
var panelScript string

func localPanel(cloud *profile, h *host) (string, error) {
	type card struct{ QR, Link string }
	var mu sync.Mutex
	var worker, binder context.CancelFunc
	var workers sync.WaitGroup
	var invitation *url.URL
	var problem string
	revision := 0
	monitorLid(func() { mu.Lock(); revision++; mu.Unlock() })
	var links [2]atomic.Int32
	presence := func() (string, string) {
		switch {
		case cloud == nil:
			return "未绑定", "off"
		case !cloud.Allowed:
			return "访问已暂停", "off"
		case links[0].Load() == 1 || links[1].Load() == 1:
			return "手机可连接", "ready"
		case links[0].Load() < 0 || links[1].Load() < 0:
			return "连接异常", "waiting"
		default:
			return "正在连接", "waiting"
		}
	}
	wake := make(chan string, 1)
	go runWakePolicy(wake)
	language := readLanguage()
	animation, _ := sharkAnimationSetting(nil)
	keepRunning, _ := keepRunningSetting(nil)
	wakeMode := "system"
	if cloud != nil && cloud.Wake != "" {
		wakeMode = cloud.Wake
	}
	wake <- wakeMode
	var temporaryMapping, initialMapping bool
	var apply func(*profile)
	apply = func(p *profile) {
		temporaryMapping, initialMapping = false, false
		peer.SetMappingAllowed(false)
		if worker != nil {
			worker()
			workers.Wait()
			worker = nil
		}
		cloud = p
		allowed := p != nil && p.Allowed
		h.setAllowed(allowed)
		if allowed {
			temporaryMapping = sharingPreference("temporary-mapping")
			peer.SetMappingAllowed(temporaryMapping)
			initialMapping = temporaryMapping && sharingPreference("initial-mapping")
			peer.SetInitialMappingAllowed(initialMapping)
			ctx, cancel := context.WithCancel(context.Background())
			peer := &peerSession{}
			worker = func() { cancel(); peer.stop() }
			if reader, ok := h.desktop.(watchReader); ok {
				workers.Add(1)
				go func() { defer workers.Done(); p.watchLoop(ctx, reader) }()
			}
			for i := range links {
				links[i].Store(0)
				workers.Add(1)
				go func() {
					defer workers.Done()
					p.work(ctx, h, peer, func(ok bool) {
						if ok {
							links[i].Store(1)
						} else {
							links[i].Store(-1)
						}
					}, func() {
						// apply waits for all workers, so leave this worker before taking mu.
						go func() {
							mu.Lock()
							defer mu.Unlock()
							if ctx.Err() != nil || cloud == nil || cloud.Token != p.Token || cloud.Device != p.Device {
								return
							}
							if binder != nil {
								binder()
								binder = nil
							}
							invitation = nil
							apply(nil)
							wakeMode = "system"
							wake <- wakeMode
							problem = "登录已失效，请在手机删除旧设备后重新扫码。"
							if err := deleteProfile(); err != nil {
								problem = err.Error()
							}
						}()
					})
				}()
			}
		}
		revision++
	}
	apply(cloud)
	invite := func() {
		if binder != nil {
			binder()
		}
		ctx, cancel := context.WithCancel(context.Background())
		binder = cancel
		invitation = nil
		problem = ""
		revision++
		go func() {
			err := deviceInvitation(ctx, func(link url.URL) {
				mu.Lock()
				defer mu.Unlock()
				if ctx.Err() == nil {
					invitation = &link
					revision++
				}
			}, func(p *profile) error {
				mu.Lock()
				defer mu.Unlock()
				if ctx.Err() != nil {
					return ctx.Err()
				}
				p.Wake = wakeMode
				if err := saveProfile(*p); err != nil {
					return err
				}
				apply(p)
				invitation = nil
				return nil
			})
			mu.Lock()
			defer mu.Unlock()
			if err != nil && ctx.Err() == nil {
				problem = err.Error()
				invitation = nil
				revision++
			}
		}()
	}
	tmpl, err := template.New("panel").Funcs(template.FuncMap{"tr": panelText}).Parse(page)
	if err != nil {
		return "", err
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return "", err
	}
	path := "/" + uuid()
	mux := http.NewServeMux()
	mux.HandleFunc("GET "+path+"/vpn", func(w http.ResponseWriter, r *http.Request) {
		if r.Host != listener.Addr().String() {
			http.Error(w, "invalid host", 400)
			return
		}
		mu.Lock()
		endpoint := productionServer
		if cloud != nil {
			endpoint = cloud.endpoint()
		}
		mu.Unlock()
		u, e := url.Parse(endpoint)
		if e != nil || u.Hostname() == "" {
			http.Error(w, "invalid endpoint", 400)
			return
		}
		ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
		defer cancel()
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Content-Type", "application/json")
		if r.URL.Query().Get("test") == "1" {
			ok := vpnHealth(ctx, endpoint)
			json.NewEncoder(w).Encode(object{"ok": ok, "path": h.recentVideoPath()})
			return
		}
		executable, _ := os.Executable()
		json.NewEncoder(w).Encode(object{"rules": vpnRules(u.Hostname(), physicalAdapters(ctx)), "application": executable})
	})
	mux.HandleFunc("GET "+path+"/ocean", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Write(oceanPage)
	})
	mux.HandleFunc("GET "+path+"/watch.js", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/javascript")
		fmt.Fprint(w, panelScript)
	})
	mux.HandleFunc("POST "+path+"/install-release", func(w http.ResponseWriter, r *http.Request) {
		installRelease(w, r, listener.Addr().String(), func() {
			mu.Lock()
			defer mu.Unlock()
			if worker != nil {
				worker()
			}
			peer.SetMappingAllowed(false)
			h.setAllowed(false)
		})
	})
	mux.HandleFunc("GET "+path+"/published-release", func(w http.ResponseWriter, r *http.Request) {
		if r.Host != listener.Addr().String() {
			w.WriteHeader(400)
			return
		}
		publishedRelease(w, r)
	})
	mux.HandleFunc("GET "+path+"/update-notice", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		build, e := strconv.Atoi(releaseBuild)
		if e != nil || r.Host != listener.Addr().String() {
			w.WriteHeader(204)
			return
		}
		ctx, cancel := context.WithTimeout(r.Context(), 6*time.Second)
		defer cancel()
		req, _ := http.NewRequestWithContext(ctx, "GET", productionServer+"/v1/updates/windows", nil)
		res, e := http.DefaultClient.Do(req)
		if e != nil {
			w.WriteHeader(502)
			return
		}
		defer res.Body.Close()
		if res.StatusCode == 204 {
			w.WriteHeader(204)
			return
		}
		var n struct {
			Build        int    `json:"build"`
			Version      string `json:"version"`
			Notes        string `json:"notes"`
			MinimumBuild int    `json:"minimumBuild"`
			Required     bool   `json:"required"`
		}
		if res.StatusCode != 200 || json.NewDecoder(res.Body).Decode(&n) != nil {
			w.WriteHeader(502)
			return
		}
		if n.Build <= build {
			w.WriteHeader(204)
			return
		}
		n.Required = build < n.MinimumBuild
		json.NewEncoder(w).Encode(n)
	})
	mux.HandleFunc("GET "+path+"/revision", func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		label, tone := presence()
		json.NewEncoder(w).Encode(map[string]any{"revision": revision, "status": panelText(language, label), "tone": tone, "bound": cloud != nil, "privacy": h.privacySettings()})
	})
	mux.HandleFunc(path, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Referrer-Policy", "same-origin")
		w.Header().Set("Content-Security-Policy", "default-src 'none'; img-src data:; style-src 'unsafe-inline'; script-src 'self'; connect-src 'self'; frame-ancestors 'none'; form-action 'self'; frame-src 'self'")
		if r.Host != listener.Addr().String() {
			w.WriteHeader(400)
			return
		}
		mu.Lock()
		defer mu.Unlock()
		if r.Method == "POST" {
			if r.Header.Get("Origin") != "http://"+r.Host {
				http.Error(w, "操作来源无效。请返回 Sharkode 主窗口重试。", http.StatusForbidden)
				return
			}
			r.Body = http.MaxBytesReader(w, r.Body, 1024)
			if err := r.ParseForm(); err != nil {
				w.WriteHeader(400)
				return
			}
			switch r.PostFormValue("action") {
			case "open-viewer":
				// The controller runs as its own process and window.
				exe, err := os.Executable()
				if err != nil {
					http.Error(w, panelText(language, "无法打开远程控制"), http.StatusInternalServerError)
					return
				}
				cmd := exec.Command(exe, "--viewer")
				if err := cmd.Start(); err != nil {
					http.Error(w, panelText(language, "无法打开远程控制"), http.StatusInternalServerError)
					return
				}
				go cmd.Wait()
				http.Redirect(w, r, path+"?page=settings", http.StatusSeeOther)
				return
			case "open-update":
				target := productionServer + "/#downloads"
				if packagedForUpdates() {
					arch := "x64"
					if runtime.GOARCH == "arm64" {
						arch = "arm64"
					}
					target = productionServer + "/downloads/windows/" + arch + ".appinstaller"
				}
				cmd := exec.Command("rundll32.exe", "url.dll,FileProtocolHandler", target)
				if err := cmd.Start(); err != nil {
					w.WriteHeader(500)
					return
				}
				go cmd.Wait()
				w.WriteHeader(204)
				return
			case "temporary-mapping", "initial-mapping":
				name := r.PostFormValue("action")
				if cloud == nil || !cloud.Allowed {
					http.Error(w, "请先开启共享。", 409)
					return
				}
				next := r.PostFormValue("enabled") == "true"
				if name == "initial-mapping" && !temporaryMapping {
					w.WriteHeader(409)
					return
				}
				_, err := panelSwitch(name, &next)
				if err == nil || !next {
					if name == "initial-mapping" {
						initialMapping = next
					} else {
						temporaryMapping = next
						peer.SetMappingAllowed(next)
						initialMapping = next && sharingPreference("initial-mapping")
					}
					peer.SetInitialMappingAllowed(initialMapping)
					revision++
				}
				if err != nil {
					http.Error(w, panelText(language, "无法保存设置"), 500)
					return
				}
				http.Redirect(w, r, path+"?page=settings#connection", http.StatusSeeOther)
				return
			case "privacy-exit-key":
				if cloud == nil {
					http.Error(w, "请先登录电脑端。", 409)
					return
				}
				if err := h.setPrivacyExitKey(r.PostFormValue("shortcut")); err != nil {
					http.Error(w, err.Error(), 409)
					return
				}
				revision++
				http.Redirect(w, r, path+"?page=settings#connection", http.StatusSeeOther)
				return
			case "privacy":
				if cloud == nil {
					http.Error(w, "请先登录电脑端。", 409)
					return
				}
				if !h.grantPrivacy(r.PostFormValue("enabled") == "true") {
					http.Error(w, panelText(language, "无法保存设置"), 500)
					return
				}
				revision++
				http.Redirect(w, r, path+"?page=settings#connection", http.StatusSeeOther)
				return
			case "keep-running":
				next := r.PostFormValue("enabled") == "true"
				if _, err := keepRunningSetting(&next); err != nil {
					http.Error(w, panelText(language, "无法保存设置"), 500)
					return
				}
				keepRunning = next
				revision++
				http.Redirect(w, r, path+"?page=settings", http.StatusSeeOther)
				return
			case "autostart":
				if err := setAutoStart(r.PostFormValue("enabled") == "true"); err != nil {
					http.Error(w, panelText(language, "无法保存设置"), http.StatusInternalServerError)
					return
				}
				revision++
				http.Redirect(w, r, path+"?page=settings", http.StatusSeeOther)
				return
			case "animation":
				next := !animation
				if _, e := sharkAnimationSetting(&next); e != nil {
					http.Error(w, "无法保存设置", 500)
					return
				}
				animation = next
				revision++
				http.Redirect(w, r, path+"?page=settings", http.StatusSeeOther)
				return
			case "language":
				code := r.PostFormValue("language")
				if !supportsLanguage(code) {
					w.WriteHeader(http.StatusBadRequest)
					return
				}
				if err := writeLanguage(code); err != nil {
					w.WriteHeader(http.StatusInternalServerError)
					return
				}
				language = code
				revision++
			case "forget":
				if cloud == nil {
					http.Redirect(w, r, path, http.StatusSeeOther)
					return
				}
				if binder != nil {
					binder()
					binder = nil
				}
				invitation = nil
				paused := *cloud
				paused.Allowed = false
				apply(&paused)
				if err := saveProfile(paused); err != nil {
					http.Error(w, panelText(language, "无法保存暂停状态"), 500)
					return
				}
				if err := paused.unlink(); err != nil && err != accountStatusError(http.StatusUnauthorized) {
					problem = panelText(language, "远程连接已暂停，解绑未完成：%@", panelText(language, err.Error()))
					http.Redirect(w, r, path+"?page=forget", http.StatusSeeOther)
					return
				}
				if err := deleteProfile(); err != nil {
					http.Error(w, panelText(language, "无法移除绑定"), 500)
					return
				}
				wakeMode = "system"
				wake <- wakeMode
				apply(nil)
				problem = ""
			case "lid":
				n, err := strconv.Atoi(r.PostFormValue("lid"))
				if cloud == nil || err != nil || n != 0 && (!lidDuration(n) || r.PostFormValue("confirmed") != "yes") {
					w.WriteHeader(400)
					return
				}
				if (n == 0 && !restoreLid(true)) || (n != 0 && !beginLid(n)) {
					http.Error(w, "请确认已接电，并检查 Windows 电源计划中的合盖动作。", 409)
					return
				}
				revision++
			case "wake":
				m := r.PostFormValue("mode")
				if cloud == nil || (m != "system" && m != "ac" && m != "online" && m != "always") {
					w.WriteHeader(400)
					return
				}
				p := *cloud
				p.Wake = m
				if err := saveProfile(p); err != nil {
					http.Error(w, panelText(language, "无法保存唤醒设置"), 500)
					return
				}
				cloud = &p
				wakeMode = m
				wake <- m
				revision++
			case "toggle":
				if cloud == nil {
					w.WriteHeader(409)
					return
				}
				p := *cloud
				p.Allowed = r.PostFormValue("allow") == "true"
				if err := saveProfile(p); err != nil {
					http.Error(w, panelText(language, "无法保存状态"), 500)
					return
				}
				apply(&p)
			case "check-code", "invite":
				checking := r.PostFormValue("action") == "check-code"
				if checking && (cloud == nil || invitation == nil || invitation.Query().Get("claim") != "") {
					w.WriteHeader(204)
					return
				}
				if cloud == nil {
					invite()
				} else {
					before := *cloud
					if binder != nil {
						binder()
					}
					ctx, cancel := context.WithCancel(context.Background())
					binder = cancel
					if !checking {
						invitation = nil
						problem = ""
						revision++
					}
					go func() {
						state, err := before.bindingState(ctx)
						if err == accountStatusError(http.StatusUnauthorized) {
							state, err = "revoked", nil
						}
						mu.Lock()
						defer mu.Unlock()
						if ctx.Err() != nil || cloud == nil || cloud.Token != before.Token || cloud.Device != before.Device {
							return
						}
						if err != nil {
							invitation = nil
							problem = err.Error()
							revision++
							return
						}
						if state == "active" {
							if !checking {
								link := before.link()
								invitation = &link
								revision++
							}
							return
						}
						paused := *cloud
						paused.Allowed = false
						apply(&paused)
						if err := deleteProfile(); err != nil {
							problem = err.Error()
							revision++
							return
						}
						apply(nil)
						invite()
					}()
				}
			default:
				w.WriteHeader(400)
				return
			}
			if r.PostFormValue("action") == "check-code" {
				w.WriteHeader(204)
				return
			}
			dest := path
			if r.PostFormValue("action") == "invite" {
				dest += "?page=code"
			}
			if r.PostFormValue("action") == "lid" || r.PostFormValue("action") == "wake" || r.PostFormValue("action") == "language" {
				dest += "?page=settings"
			}
			http.Redirect(w, r, dest, http.StatusSeeOther)
			return
		}
		if r.Method != "GET" {
			w.WriteHeader(405)
			return
		}
		var selected *card
		link := invitation
		user := ""
		allowed := false
		if cloud != nil {
			user = cloud.Username
			allowed = cloud.Allowed

		}
		codeID := ""
		if link != nil {
			id := link.Query().Get("device")
			if len(id) >= 4 {
				codeID = strings.ToUpper(id[len(id)-4:])
			}
			img, e := bindingCode(link.String())
			if e != nil {
				http.Error(w, panelText(language, "二维码生成失败"), 500)
				return
			}
			selected = &card{base64.StdEncoding.EncodeToString(img), link.String()}
		}
		view := r.URL.Query().Get("page")
		if cloud == nil && view != "code" && view != "settings" {
			view = "unbound"
		}
		label, tone := presence()
		var out bytes.Buffer
		err := tmpl.Execute(&out, struct {
			Status, Tone                                                                 string
			Language                                                                     string
			Languages                                                                    []struct{ Code, Name string }
			View                                                                         string
			Card                                                                         *card
			Mark, Wordmark, User, Ocean, Script, Error, Computer, CodeID, Wake           string
			Revision                                                                     int
			Privacy                                                                      privacySettings
			ExitKeys                                                                     []string
			TemporaryMapping, InitialMapping, Allowed, Animation, KeepRunning, AutoStart bool
			Version                                                                      string
			Lid                                                                          string
		}{
			panelText(language, label), tone, language, panelLanguages, view, selected, base64.StdEncoding.EncodeToString(brandMark), base64.StdEncoding.EncodeToString(wordmark), user, path + "/ocean", path + "/watch.js", problem, h.name, codeID, wakeMode, revision, h.privacySettings(), privacyExitKeys, temporaryMapping, initialMapping, allowed, animation, keepRunning, view == "settings" && autoStartEnabled(), localReleaseLabel(), activeLidLabel(view),
		})
		if err != nil {
			http.Error(w, "无法显示 Sharkode 界面，请关闭并重新打开应用。", 500)
			return
		}
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Write(out.Bytes())
	})
	server := http.Server{Handler: mux, ReadHeaderTimeout: 5 * time.Second}
	go server.Serve(listener)
	return "http://" + listener.Addr().String() + path, nil
}

var updated bool

func main() {
	if len(os.Args) == 2 && os.Args[1] == "--apply-update" {
		if err := applyStagedUpdate(); err != nil {
			showStartupError(err)
		}
		return
	}
	flag.BoolVar(&updated, "updated", false, "Clean up the completed desktop update")
	forget := flag.Bool("forget-account", false, "Revoke the stored account pairing on this PC")
	viewer := flag.Bool("viewer", false, "Open the window that controls another computer")
	flag.Parse()
	if *viewer {
		runViewer()
		return
	}
	if *forget {
		p, err := readProfile()
		if err != nil {
			log.Fatal(err)
		}
		if p != nil {
			if err := p.unlink(); err != nil && err != accountStatusError(http.StatusUnauthorized) {
				log.Fatal(err)
			}
		}
		if err := deleteProfile(); err != nil {
			log.Fatal(err)
		}
		return
	}
	device := platformDesktop()
	if device == nil {
		return
	}
	release, err := prepareDesktopWindow()
	if err != nil {
		showStartupError(err)
		return
	}
	if release == nil {
		return
	}
	defer release()

	defer restoreLid(true)
	h := newHost(device)
	cloud, err := readProfile()
	if err != nil {
		showStartupError(err)
		return
	}
	panel, err := localPanel(cloud, h)
	if err != nil {
		showStartupError(err)
		return
	}
	if err := runDesktopWindow(panel); err != nil {
		showStartupError(err)
	}
}

func activeLidLabel(view string) string {
	if view != "settings" {
		return ""
	}
	lidMu.Lock()
	defer lidMu.Unlock()
	if l, e := currentLease(); e == nil {
		return "至 " + l.Until.Format("15:04")
	}
	code, _ := lidPlan("", -1, -1)
	if code < 0 || code > 3 {
		return ""
	}
	return []string{"不采取任何操作", "睡眠", "休眠", "关机"}[code]
}
