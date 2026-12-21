package main

// A direct WebRTC session from this Windows controller to a paired host.
// It follows the phone clients' protocol: status, peerOffer/answer, trickled
// candidates, a 5 s peerLease renewal, one media selection at a time, an
// ordered input lane with receipts and "rpc" calls on the request channel.

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"sharkode/peer"
	"sync"
	"sync/atomic"
	"time"
)

type viewerFrame struct {
	data   []byte // Annex B access unit
	key    bool
	target string
}

type remoteSession struct {
	sig       signaler
	link      *peer.Link
	leaseID   string
	platform  string
	computer  string
	clipboard bool
	rpc       atomic.Bool
	input     bool

	ctx    context.Context
	cancel context.CancelFunc
	frames chan viewerFrame
	notify func(kind, message string)

	mu        sync.Mutex
	instance  string
	frame     string
	frameAt   time.Time
	selection string
	target    string
	waitKey   bool
	acks      map[string]chan string
	ended     error
}

var errSessionEnded = errors.New("连接已断开。")

func stateBool(s map[string]json.RawMessage, key string) bool {
	var v bool
	return json.Unmarshal(s[key], &v) == nil && v
}

func stateString(s map[string]json.RawMessage, key string) string {
	var v string
	_ = json.Unmarshal(s[key], &v)
	return v
}

// connectRemote negotiates a direct link. notify reports asynchronous
// events ("error", "ended", "receipt") to the user interface.
func connectRemote(ctx context.Context, sig signaler, stun string, notify func(kind, message string)) (*remoteSession, error) {
	status, err := sig.call(ctx, map[string]any{"status": map[string]any{}})
	if err != nil {
		return nil, err
	}
	if !stateBool(status, "supportsPeer") || !stateBool(status, "mediaPush") {
		return nil, errors.New("这台电脑暂不支持实时画面，请更新它的 Sharkode。")
	}
	var last error
	for _, thorough := range []bool{false, true} {
		s, err := negotiate(ctx, sig, stun, thorough, stateBool(status, "trickleV1"))
		if err == nil {
			s.computer = stateString(status, "computer")
			s.notify = notify
			if s.notify == nil {
				s.notify = func(string, string) {}
			}
			s.start()
			return s, nil
		}
		last = err
		var rejected remoteRejected
		if ctx.Err() != nil || errors.As(err, &rejected) || err == errViewerSignIn || err == errViewerAccess {
			break
		}
	}
	return nil, last
}

func negotiate(ctx context.Context, sig signaler, stun string, thorough, trickle bool) (*remoteSession, error) {
	link, err := peer.NewViewerLink(stun, "", "auto", thorough)
	if err != nil {
		return nil, err
	}
	ok := false
	defer func() {
		if !ok {
			link.Close()
		}
	}()
	if err = link.EnableVideoReceiver(); err != nil {
		return nil, err
	}
	if trickle {
		link.EnableTrickle()
	}
	offer, err := link.Offer()
	if err != nil {
		return nil, err
	}
	id := uuid()
	state, err := sig.call(ctx, map[string]any{"peerOffer": map[string]any{"_0": id, "_1": offer}})
	if err != nil {
		return nil, err
	}
	answer := stateString(state, "peerAnswer")
	if answer == "" {
		return nil, errors.New("这台电脑未接受直连。")
	}
	if err = link.Accept(answer); err != nil {
		return nil, err
	}
	stopTrickle := make(chan struct{})
	defer close(stopTrickle)
	if trickle {
		go trickleCandidates(ctx, sig, link, id, stopTrickle)
	}
	if !link.ViewerReady(6000) {
		return nil, fmt.Errorf("无法直连这台电脑（%s）。请检查两台电脑的网络或 VPN 设置。", link.FailureCategory())
	}
	s := &remoteSession{
		sig: sig, link: link, leaseID: id,
		platform:  stateString(state, "hostPlatform"),
		clipboard: stateBool(state, "supportsClipboard"),
		frames:    make(chan viewerFrame, 96),
		acks:      map[string]chan string{},
	}
	if stateBool(state, "independentInput") && link.OpenInput() == nil {
		for deadline := time.Now().Add(3 * time.Second); time.Now().Before(deadline); time.Sleep(10 * time.Millisecond) {
			if link.InputReady() {
				s.input = true
				break
			}
		}
	}
	s.rpc.Store(stateBool(state, "directRPC"))
	s.ctx, s.cancel = context.WithCancel(context.Background())
	ok = true
	return s, nil
}

// Same schedule as the phone clients. A lost snapshot is retried without
// extending the readiness deadline.
func trickleCandidates(ctx context.Context, sig signaler, link *peer.Link, id string, stop <-chan struct{}) {
	start := time.Now()
	for _, ms := range []int{0, 80, 230, 480, 850, 1250, 1700, 2250, 2900, 3550, 4200} {
		select {
		case <-stop:
			return
		case <-ctx.Done():
			return
		case <-time.After(time.Until(start.Add(time.Duration(ms) * time.Millisecond))):
		}
		sent := link.CandidateBatch()
		if sent == "" {
			return
		}
		call, cancel := context.WithTimeout(ctx, 1600*time.Millisecond)
		state, err := sig.call(call, map[string]any{"peerCandidates": map[string]any{"_0": id, "_1": sent}})
		cancel()
		if err != nil {
			continue
		}
		if link.ApplyBatch(stateString(state, "peerUpdates")) == nil && link.ExchangeDone(sent) {
			return
		}
	}
}

func (s *remoteSession) start() {
	go s.renewLease()
	go s.readVideo()
	if s.input {
		go s.readReceipts()
	}
}

func (s *remoteSession) end(err error) {
	s.mu.Lock()
	first := s.ended == nil
	if first {
		s.ended = err
	}
	for id, ch := range s.acks {
		close(ch)
		delete(s.acks, id)
	}
	s.mu.Unlock()
	if first {
		s.cancel()
		s.link.Close()
		if err != errSessionEnded {
			s.notify("ended", err.Error())
		}
	}
}

func (s *remoteSession) Close() { s.end(errSessionEnded) }

func (s *remoteSession) Err() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.ended
}

// The host grants 15 s per lease. Renew every 5 s; give up after the grant
// has certainly lapsed.
func (s *remoteSession) renewLease() {
	last := time.Now()
	ticker := time.NewTicker(5 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-s.ctx.Done():
			return
		case <-ticker.C:
		}
		ctx, cancel := context.WithTimeout(s.ctx, 4*time.Second)
		_, err := s.sig.call(ctx, map[string]any{"peerLease": map[string]any{"_0": s.leaseID}})
		cancel()
		var rejected remoteRejected
		switch {
		case err == nil:
			last = time.Now()
		case errors.As(err, &rejected), err == errViewerSignIn, err == errViewerAccess:
			s.end(err)
			return
		case time.Since(last) >= 15*time.Second:
			s.end(errors.New("与这台电脑的连接已超时。"))
			return
		}
	}
}

// open starts or switches the shared window. target is a window id from
// windows(), "desktop" or a "$display-…" id.
func (s *remoteSession) open(target, quality string) error {
	if target == "" {
		return errors.New("请选择要控制的窗口。")
	}
	switch quality {
	case "", "auto", "smooth", "hd", "original":
	default:
		return errors.New("画质参数无效。")
	}
	if quality == "" {
		quality = "auto"
	}
	selection := uuid()
	raw, _ := json.Marshal(map[string]any{"mediaWindow": target, "selection": selection, "quality": quality})
	s.mu.Lock()
	s.selection, s.target, s.frame, s.waitKey = selection, target, "", true
	s.mu.Unlock()
	if err := s.link.Send(raw); err != nil {
		s.end(errors.New("画面请求发送失败，连接已断开。"))
		return err
	}
	return nil
}

func (s *remoteSession) readVideo() {
	quiet := time.Now()
	for s.ctx.Err() == nil {
		packet, err := s.link.ReadVideo(600)
		if err != nil {
			s.end(errors.New("画面连接已断开。"))
			return
		}
		if len(packet) <= 4 {
			s.mu.Lock()
			waiting := s.selection != "" && s.frame == ""
			s.mu.Unlock()
			if waiting && time.Since(quiet) > 400*time.Millisecond {
				s.link.RequestRefresh()
			}
			continue
		}
		quiet = time.Now()
		meta, payload, ok := splitVideoPacket(packet)
		if !ok {
			continue
		}
		var snap struct {
			Instance       string `json:"instance"`
			VideoSelection string `json:"videoSelection"`
			Frame          struct {
				ID     string `json:"id"`
				Target string `json:"target"`
			} `json:"frame"`
		}
		if json.Unmarshal(meta, &snap) != nil || snap.Frame.ID == "" {
			continue
		}
		data, key := annexB(payload)
		if data == nil {
			continue
		}
		s.mu.Lock()
		if s.selection == "" || !equalID(snap.VideoSelection, s.selection) {
			s.mu.Unlock()
			continue
		}
		s.instance, s.frame, s.frameAt = snap.Instance, snap.Frame.ID, time.Now()
		if s.waitKey && !key {
			s.mu.Unlock()
			s.link.RequestRefresh()
			continue
		}
		s.waitKey = false
		select {
		case s.frames <- viewerFrame{data: data, key: key, target: snap.Frame.Target}:
			s.mu.Unlock()
		default:
			// The page fell behind. A delta frame cannot be skipped, so drop
			// until the next independent picture.
			s.waitKey = true
			s.mu.Unlock()
			s.link.RequestRefresh()
		}
	}
}

func splitVideoPacket(packet []byte) (meta, payload []byte, ok bool) {
	if len(packet) < 4 {
		return nil, nil, false
	}
	n := int(binary.BigEndian.Uint32(packet))
	if n <= 0 || n >= len(packet)-4 {
		return nil, nil, false
	}
	return packet[4 : 4+n], packet[4+n:], true
}

// annexB converts length-prefixed AVC NAL units into start-code form, which
// WebCodecs decodes without an avcC description. key reports an IDR slice.
func annexB(avcc []byte) ([]byte, bool) {
	out := make([]byte, 0, len(avcc)+16)
	key := false
	for rest := avcc; len(rest) > 0; {
		if len(rest) < 4 {
			return nil, false
		}
		n := int(binary.BigEndian.Uint32(rest))
		if n < 1 || n > len(rest)-4 {
			return nil, false
		}
		nal := rest[4 : 4+n]
		key = key || nal[0]&31 == 5
		out = append(out, 0, 0, 0, 1)
		out = append(out, nal...)
		rest = rest[4+n:]
	}
	return out, key
}

func (s *remoteSession) readReceipts() {
	for s.ctx.Err() == nil {
		raw, err := s.link.ReadInput(1200)
		if err != nil {
			return
		}
		var ack struct {
			ID     string `json:"id"`
			Reason string `json:"reason"`
		}
		if len(raw) <= 1 || json.Unmarshal(raw, &ack) != nil || ack.ID == "" {
			continue
		}
		s.mu.Lock()
		ch := s.acks[ack.ID]
		delete(s.acks, ack.ID)
		s.mu.Unlock()
		if ch != nil {
			ch <- ack.Reason
			close(ch)
		} else if ack.Reason != "" {
			s.notify("receipt", ack.Reason)
		}
	}
}

// gesture sends one action. With wait, it returns the host's refusal or a
// timeout; otherwise refusals arrive later through notify.
func (s *remoteSession) gesture(name string, args any, wait bool) error {
	id := uuid()
	s.mu.Lock()
	if s.ended != nil {
		s.mu.Unlock()
		return errSessionEnded
	}
	instance, frame := s.instance, s.frame
	if frame == "" || time.Since(s.frameAt) > 5*time.Second {
		s.mu.Unlock()
		return errors.New("还没有收到最新画面，请稍候再操作。")
	}
	var ack chan string
	pointer := name == "pointerMove"
	if s.input && !pointer && wait {
		ack = make(chan string, 1)
		s.acks[id] = ack
	}
	s.mu.Unlock()
	action := map[string]any{"id": id, "instance": instance, "frame": frame, "gesture": map[string]any{name: args}}
	if !s.input {
		// Older hosts without an input lane accept relayed control calls.
		_, err := s.sig.call(s.ctx, map[string]any{"control": map[string]any{"_0": action}})
		return err
	}
	raw, err := json.Marshal(action)
	if err != nil {
		return err
	}
	if err = s.link.SendInput(raw); err != nil {
		s.mu.Lock()
		delete(s.acks, id)
		s.mu.Unlock()
		if pointer {
			return nil // A dropped hover sample is harmless.
		}
		return errors.New("操作发送失败，请稍后重试。")
	}
	if ack == nil {
		return nil
	}
	select {
	case reason, ok := <-ack:
		if !ok {
			return errSessionEnded
		}
		if reason != "" {
			return remoteRejected{reason}
		}
		return nil
	case <-time.After(4 * time.Second):
		s.mu.Lock()
		delete(s.acks, id)
		s.mu.Unlock()
		return errors.New("未收到电脑回执，请查看画面确认是否已执行。")
	}
}

// request runs a call on the direct request channel when the host allows
// it, falling back to the encrypted relay.
func (s *remoteSession) request(req map[string]any, ms int) (map[string]json.RawMessage, error) {
	if s.rpc.Load() {
		body, err := json.Marshal(map[string]any{"rpc": req})
		if err != nil {
			return nil, err
		}
		if raw, err := s.link.Exchange(body, ms); err == nil {
			return replyState(raw)
		}
		// Exchange retires the channel after an ambiguous reply.
		s.rpc.Store(false)
	}
	ctx, cancel := context.WithTimeout(s.ctx, time.Duration(ms)*time.Millisecond+2*time.Second)
	defer cancel()
	return s.sig.call(ctx, req)
}

func (s *remoteSession) windows() ([]windowTarget, error) {
	var state map[string]json.RawMessage
	var err error
	s.mu.Lock()
	streaming := s.selection != ""
	s.mu.Unlock()
	if streaming {
		state, err = s.request(map[string]any{"windows": map[string]any{}}, 3000)
	} else {
		// Before a media selection the host's request channel only serves
		// pictures, so the list travels through the relay.
		ctx, cancel := context.WithTimeout(s.ctx, 12*time.Second)
		state, err = s.sig.call(ctx, map[string]any{"windows": map[string]any{}})
		cancel()
	}
	if err != nil {
		return nil, err
	}
	var list []windowTarget
	if json.Unmarshal(state["windows"], &list) != nil {
		return nil, errors.New("窗口列表无效。")
	}
	return list, nil
}

func (s *remoteSession) remoteClipboard() (string, error) {
	if !s.clipboard {
		return "", errors.New("这台电脑暂不支持剪贴板同步。")
	}
	state, err := s.request(map[string]any{"clipboard": map[string]any{"_0": "read"}}, 4000)
	if err != nil {
		return "", err
	}
	return stateString(state, "clipboardText"), nil
}

func (s *remoteSession) setRemoteClipboard(text string) error {
	if !s.clipboard {
		return errors.New("这台电脑暂不支持剪贴板同步。")
	}
	if !validClipboardText(text) {
		return errClipboardText
	}
	_, err := s.request(map[string]any{"clipboard": map[string]any{"_0": "write", "_1": text}}, 6000)
	return err
}

func (s *remoteSession) route() string {
	if s.link == nil {
		return ""
	}
	return s.link.Route()
}
