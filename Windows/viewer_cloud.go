package main

// The Windows controller ("viewer") signs in with an account, pairs with
// another computer's link and sends encrypted calls through the gateway,
// exactly like the phone clients. The gateway only forwards ciphertext.

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"
)

// viewerAccount is the controller's saved state. Key is the paired host's
// AES-256 key from its pairing link; it never leaves this computer.
type viewerAccount struct {
	Server   string `json:"server"`
	Username string `json:"username,omitempty"`
	Token    string `json:"token,omitempty"`
	Device   string `json:"device,omitempty"`
	Key      []byte `json:"key,omitempty"`
	Computer string `json:"computer,omitempty"`
}

func (a viewerAccount) signedIn() bool { return a.Token != "" }
func (a viewerAccount) paired() bool   { return a.Device != "" && len(a.Key) == 32 }

// remoteRejected carries a host's own refusal text to the user.
type remoteRejected struct{ message string }

func (e remoteRejected) Error() string { return e.message }

var errViewerSignIn = errors.New("登录已过期，请重新登录。")
var errViewerAccess = errors.New("没有这台电脑的访问权限，请重新粘贴配对链接。")

type cloudClient struct {
	http *http.Client
	mu   sync.Mutex
	acct viewerAccount
	skew time.Duration // gateway clock minus local clock
}

func newCloudClient(a viewerAccount) *cloudClient {
	if a.Server == "" {
		a.Server = productionServer
	}
	return &cloudClient{acct: a, http: &http.Client{Timeout: 18 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}}
}

func (c *cloudClient) account() viewerAccount {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.acct
}

func (c *cloudClient) update(f func(*viewerAccount)) viewerAccount {
	c.mu.Lock()
	defer c.mu.Unlock()
	f(&c.acct)
	return c.acct
}

func (c *cloudClient) endpoint() string {
	return profile{Server: c.account().Server}.endpoint()
}

// stunServer reuses the gateway's host name, as the phone clients do.
func (c *cloudClient) stunServer() string {
	u, err := url.Parse(c.endpoint())
	if err != nil || u.Hostname() == "" {
		return ""
	}
	return "stun:" + u.Hostname() + ":443"
}

func clientHeader() string {
	version, build := releaseVersion, releaseBuild
	if version == "" {
		version = "0.0"
	}
	if build == "" {
		build = "0"
	}
	return "Windows/" + version + "/" + build
}

// post returns the body of a 2xx response, or the status as an error.
func (c *cloudClient) post(ctx context.Context, path string, body any, headers map[string]string) ([]byte, error) {
	raw, err := json.Marshal(body)
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, "POST", c.endpoint()+"/v1/"+path, bytes.NewReader(raw))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Sharkode-Meter", "1")
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	if token := c.account().Token; token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return nil, fmt.Errorf("无法连接服务器：%w", err)
	}
	defer resp.Body.Close()
	if date, e := http.ParseTime(resp.Header.Get("Date")); e == nil && resp.StatusCode/100 == 2 {
		c.mu.Lock()
		c.skew = time.Until(date)
		c.mu.Unlock()
	}
	if resp.StatusCode/100 != 2 {
		return nil, viewerStatusError(path, resp.StatusCode)
	}
	return io.ReadAll(io.LimitReader(resp.Body, 12<<20))
}

func viewerStatusError(path string, status int) error {
	call := strings.HasPrefix(path, "devices/")
	switch {
	case path == "login" && status == 401:
		return errors.New("账号或密码错误。")
	case path == "login" && status == 429:
		return errors.New("尝试次数过多，请一分钟后再试。")
	case status == 401:
		return errViewerSignIn
	case call && status == 403:
		return errViewerAccess
	case call && status == 504:
		return errors.New("电脑未响应，请确认它已开启 Sharkode 并允许远程连接。")
	case call && status == 503:
		return errors.New("连接服务繁忙，请稍后重试。")
	case status == 412:
		return errors.New("请更新 Sharkode 后再连接。")
	case status == 402:
		return errors.New("当前套餐的额度已用完。")
	}
	return accountStatusError(status)
}

func (c *cloudClient) login(ctx context.Context, server, username, password string) error {
	server = strings.TrimRight(strings.TrimSpace(server), "/")
	if server == "" {
		server = productionServer
	}
	if u, err := url.Parse(server); err != nil || u.Scheme != "https" && !(u.Scheme == "http" && isLoopbackHost(u.Hostname())) || u.Host == "" {
		return errors.New("服务器地址无效，请使用 https:// 开头的地址。")
	}
	username = strings.TrimSpace(username)
	if username == "" || password == "" {
		return errors.New("请输入账号和密码。")
	}
	c.update(func(a *viewerAccount) { *a = viewerAccount{Server: server} })
	raw, err := c.post(ctx, "login", map[string]string{"Username": username, "Password": password}, nil)
	if err != nil {
		return err
	}
	var reply struct{ Token, Username string }
	if json.Unmarshal(raw, &reply) != nil || reply.Token == "" {
		return errors.New("登录响应无效。")
	}
	if reply.Username == "" {
		reply.Username = username
	}
	c.update(func(a *viewerAccount) { a.Token, a.Username = reply.Token, reply.Username })
	return nil
}

func isLoopbackHost(host string) bool {
	ip := net.ParseIP(host)
	return host == "localhost" || ip != nil && ip.IsLoopback()
}

// pairingLink is what the other computer's panel shows next to its QR code:
// sharkode://gateway:443?device=<uuid>[&claim=<secret>]#<base64 key>
type pairingLink struct {
	host, device, claim string
	key                 []byte
}

func parsePairingLink(s string) (pairingLink, error) {
	invalid := errors.New("请粘贴另一台电脑上显示的完整配对链接。")
	u, err := url.Parse(strings.TrimSpace(s))
	if err != nil || u.Scheme != "sharkode" && u.Scheme != "pulselink" {
		return pairingLink{}, invalid
	}
	device := strings.ToLower(u.Query().Get("device"))
	if !validUUID(device) {
		return pairingLink{}, invalid
	}
	key, err := base64.StdEncoding.DecodeString(u.Fragment)
	if err != nil || len(key) != 32 {
		return pairingLink{}, errors.New("配对链接不完整，请重新复制。")
	}
	return pairingLink{host: u.Hostname(), device: device, claim: u.Query().Get("claim"), key: key}, nil
}

func validUUID(s string) bool {
	if len(s) != 36 {
		return false
	}
	for i, r := range s {
		switch i {
		case 8, 13, 18, 23:
			if r != '-' {
				return false
			}
		default:
			if !strings.ContainsRune("0123456789abcdefABCDEF", r) {
				return false
			}
		}
	}
	return true
}

// pair claims a fresh binding code or reuses an active binding.
func (c *cloudClient) pair(ctx context.Context, link string) error {
	if !c.account().signedIn() {
		return errors.New("请先登录。")
	}
	p, err := parsePairingLink(link)
	if err != nil {
		return err
	}
	if u, e := url.Parse(c.endpoint()); e == nil && p.host != "" && !strings.EqualFold(u.Hostname(), p.host) && !strings.EqualFold(profile{Server: "https://" + p.host}.endpoint(), c.endpoint()) {
		return fmt.Errorf("这个配对链接属于服务器 %s，与当前登录的服务器不同。", p.host)
	}
	if p.claim != "" {
		if _, err = c.post(ctx, "enroll/claim", map[string]string{"device": p.device, "secret": p.claim}, nil); err != nil {
			return err
		}
	} else {
		raw, err := c.post(ctx, "commerce/binding-state", map[string]string{"device": p.device}, nil)
		if err != nil {
			return err
		}
		var state struct{ State string }
		if json.Unmarshal(raw, &state) != nil || state.State != "active" {
			return errors.New("绑定码已失效，请在那台电脑上刷新后重试。")
		}
	}
	c.update(func(a *viewerAccount) { a.Device, a.Key, a.Computer = p.device, p.key, "" })
	return nil
}

// signaler sends one authenticated request to the paired host and returns
// its state object. Tests replace the gateway with the host itself.
type signaler interface {
	call(ctx context.Context, req map[string]any) (map[string]json.RawMessage, error)
}

func (c *cloudClient) call(ctx context.Context, req map[string]any) (map[string]json.RawMessage, error) {
	a := c.account()
	if !a.paired() {
		return nil, errors.New("请先配对一台电脑。")
	}
	block, err := aes.NewCipher(a.Key)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return nil, err
	}
	id := uuid()
	c.mu.Lock()
	now := time.Now().Add(c.skew)
	c.mu.Unlock()
	plain, err := json.Marshal(map[string]any{"request": req, "expires": float64(now.UnixMilli())/1000 + 15})
	if err != nil {
		return nil, err
	}
	// Associated data is lowercase on every platform; the wire ID is
	// uppercase like Swift's UUID for legacy gateways.
	aad := a.Device + "/" + id + "/"
	nonce := make([]byte, gcm.NonceSize())
	if _, err = rand.Read(nonce); err != nil {
		return nil, err
	}
	sealed := gcm.Seal(nonce, nonce, plain, []byte(aad+"call"))
	headers := map[string]string{"X-Sharkode-Client": clientHeader()}
	switch {
	case req["peerLease"] != nil:
		headers["X-Sharkode-Video"] = "direct"
	case req["screen"] != nil || req["window"] != nil || req["videoWindow"] != nil:
		headers["X-Sharkode-Video"] = "relay"
	case req["attachment"] != nil:
		headers["X-Sharkode-Traffic"] = "attachment"
	}
	raw, err := c.post(ctx, "devices/"+a.Device+"/call", map[string]string{"id": strings.ToUpper(id), "data": base64.StdEncoding.EncodeToString(sealed)}, headers)
	if err != nil {
		return nil, err
	}
	var reply struct {
		ID   string `json:"id"`
		Data []byte `json:"data"`
	}
	if json.Unmarshal(raw, &reply) != nil || !strings.EqualFold(reply.ID, id) || len(reply.Data) < gcm.NonceSize() {
		return nil, errors.New("回执不匹配。")
	}
	opened, err := gcm.Open(nil, reply.Data[:gcm.NonceSize()], reply.Data[gcm.NonceSize():], []byte(aad+"reply"))
	if err != nil {
		return nil, errors.New("回执无法解密，请重新配对。")
	}
	return replyState(opened)
}

// replyState unwraps {"state":{"_0":{...}}} or turns {"rejected":{"_0":..}}
// into a remoteRejected error.
func replyState(raw []byte) (map[string]json.RawMessage, error) {
	var reply struct {
		State struct {
			Value map[string]json.RawMessage `json:"_0"`
		} `json:"state"`
		Rejected *struct {
			Message string `json:"_0"`
		} `json:"rejected"`
	}
	if err := json.Unmarshal(raw, &reply); err != nil {
		return nil, errors.New("电脑回执无效。")
	}
	if reply.Rejected != nil {
		return nil, remoteRejected{reply.Rejected.Message}
	}
	if reply.State.Value == nil {
		return nil, errors.New("电脑回执无效。")
	}
	return reply.State.Value, nil
}
