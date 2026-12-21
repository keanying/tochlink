package main

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"net/url"
	"sharkode/peer"
	"sync"
	"time"
)

type peerSession struct {
	control     sync.Mutex
	pending     *peer.Link
	nextID      string
	nextExpires time.Time
	stopped     bool
	owner       *host
	sync.Mutex
	p           *peer.Link
	id          string
	expires     time.Time
	holdTicket  string
	holdUntil   time.Time
	relayCancel context.CancelFunc
}

func (s *peerSession) releaseInput() {
	if s.owner != nil {
		if d, ok := s.owner.desktop.(interface{ releasePeerInput() }); ok {
			d.releasePeerInput()
		}
	}
}

func (s *peerSession) stop() {
	s.control.Lock()
	defer s.control.Unlock()
	s.Lock()
	s.stopped = true
	s.holdTicket = ""
	next := s.pending
	s.pending = nil
	s.releaseInput()
	old := s.p
	if s.relayCancel != nil {
		s.relayCancel()
		s.relayCancel = nil
	}
	s.p = nil
	s.Unlock()
	if next != nil {
		next.Close()
	}
	if old != nil {
		old.Close()
	}
}

type mediaRequest struct {
	MediaWindow, Selection, Quality           string
	HoldSeconds                               int `json:"holdSeconds,omitempty"`
	CompactVideo, PaceVideo, PrioritizeFrames bool
}
type pacedVideoKey struct{}

func (m mediaRequest) videoContext(ctx context.Context) context.Context {
	q := m.Quality
	if m.PrioritizeFrames && m.CompactVideo && !m.PaceVideo && (q == "relay-low" || q == "auto" || q == "smooth") {
		return context.WithValue(ctx, qualityKey{}, "direct-fast")
	}
	if m.CompactVideo && (q == "" || q == "auto") {
		q = "smooth"
		if m.PaceVideo {
			ctx = context.WithValue(ctx, pacedVideoKey{}, true)
		}
	}
	return context.WithValue(ctx, qualityKey{}, q)
}

func (m mediaRequest) reduceForLoss(congested bool) bool {
	return congested && !m.PaceVideo && (m.Quality == "" || m.Quality == "auto")
}

type weakDirectKey struct{}

func (m mediaRequest) captureContext(ctx context.Context, reduced bool) context.Context {
	ctx = m.videoContext(ctx)
	if m.reduceForLoss(reduced) {
		return context.WithValue(ctx, weakDirectKey{}, true)
	}
	return ctx
}

func (s *peerSession) run(h *host, p *peer.Link, accounts ...profile) {
	go s.systemAudio(h, p)
	defer p.SetSpeakerAllowed(false)
	defer p.Close()
	for {
		raw, e := p.Read(12000)
		if e != nil {
			return
		}
		var media mediaRequest
		if json.Unmarshal(raw, &media) == nil && media.MediaWindow != "" && media.HoldSeconds == 0 && s.valid(p) {
			s.runMedia(h, p, media, accounts...)
			return
		}
		var req map[string]json.RawMessage
		if json.Unmarshal(raw, &req) != nil || len(req) != 1 || req["screen"] == nil && req["window"] == nil {
			return
		}
		if !s.valid(p) {
			return
		}
		r := h.handle(req)
		if !s.valid(p) {
			return
		}
		b, e := json.Marshal(r)
		if e != nil || p.Send(b) != nil {
			return
		}
		if reply, ok := r["state"].(object); ok && reply["_0"] != nil {
			p.SetSpeakerAllowed(true)
			h.recordVideoPath("点对点直连")
		}
	}
}

// Serialize capture shutdown and startup while retaining the negotiated ICE link.
func (s *peerSession) runMedia(h *host, p *peer.Link, media mediaRequest, accounts ...profile) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	changes := make(chan mediaRequest, 1)
	if media.Selection != "" {
		go func() {
			defer close(changes)
			for ctx.Err() == nil {
				raw, err := p.Read(60_000)
				if err != nil {
					if err.Error() == "peer timed out" && s.alive(p) {
						continue
					}
					return
				}
				var call struct {
					RPC       map[string]json.RawMessage `json:"rpc"`
					Companion bool                       `json:"companion"`
				}
				if json.Unmarshal(raw, &call) == nil && call.RPC != nil {
					if len(accounts) != 1 || !s.valid(p) || !(directAllowed(call.RPC) || call.Companion && companionAllowed(call.RPC)) {
						return
					}
					s.control.Lock()
					if !s.valid(p) {
						s.control.Unlock()
						return
					}
					result, err := accounts[0].execute(ctx, h, s, call.RPC)
					s.control.Unlock()
					if err != nil || !s.valid(p) {
						return
					}
					reply, err := json.Marshal(result)
					if err != nil || p.Send(reply) != nil {
						return
					}
					continue
				}
				var next mediaRequest
				if json.Unmarshal(raw, &next) != nil || len(next.Selection) != 36 || next.MediaWindow == "" || !s.valid(p) {
					return
				}
				select {
				case changes <- next:
				case <-ctx.Done():
					return
				}
			}
		}()
	}
	profileChange := false
	for s.valid(p) {
		if !profileChange && media.Selection != "" {
			h.Lock()
			clear(h.frames)
			h.focusID, h.focusWindow = "", ""
			h.Unlock()
		}
		profileChange = false
		reduced := media.reduceForLoss(p.VideoCongested())
		adjust := make(chan struct{}, 1)
		capture, stop := context.WithCancel(ctx)
		done := make(chan struct{})
		go func(active mediaRequest) {
			defer close(done)
			var recovery videoRecovery
			var writeFailed bool
			err := h.streamVideo(active.captureContext(capture, reduced), active.MediaWindow, func() bool { return s.valid(p) }, func(snap object, b []byte, sets [][]byte, t float64) error {
				if !s.valid(p) {
					return context.Canceled
				}
				if active.reduceForLoss(p.VideoCongested()) != reduced {
					// Only the capture owner may replace the encoder. Preserve
					// the current window, frame identities and control session.
					select {
					case adjust <- struct{}{}:
					default:
					}
				}
				if !recovery.allow(time.Now(), len(sets) > 0, p.TakeVideoRefresh()) {
					return nil
				}
				if active.Selection != "" {
					snap["videoSelection"] = active.Selection
				}
				meta, e := json.Marshal(snap)
				if e != nil {
					return e
				}
				var avcc []byte
				for _, n := range sets {
					avcc = binary.BigEndian.AppendUint32(avcc, uint32(len(n)))
					avcc = append(avcc, n...)
				}
				avcc = append(avcc, b...)
				err := p.WriteVideo(meta, avcc, int64(t*90000))
				writeFailed = err != nil
				if err == nil {
					p.SetSpeakerAllowed(true)
					h.recordVideoPath("点对点直连")
				}
				return err
			})
			if err != nil && err != context.Canceled && !writeFailed && capture.Err() == nil && s.valid(p) {
				p.ReportCaptureFailure()
			}
		}(media)
		select {
		case <-adjust:
			stop()
			<-done
			profileChange = true
		case next, ok := <-changes:
			stop()
			<-done
			if !ok {
				return
			}
			if next.HoldSeconds != 0 {
				p.SetSpeakerAllowed(false)
				if next.MediaWindow != media.MediaWindow || next.Selection == media.Selection || !s.park(p, next) {
					return
				}
				h.Lock()
				clear(h.frames)
				h.focusID, h.focusWindow = "", ""
				h.Unlock()
				// The media reader and input lane remain attached, with no
				// authorization to capture or act until a new paired grant.
				timer := time.NewTimer(time.Duration(next.HoldSeconds) * time.Second)
				select {
				case next, ok = <-changes:
					timer.Stop()
					if !ok || next.HoldSeconds != 0 || !s.valid(p) {
						return
					}
				case <-timer.C:
					return
				}
			}
			media = next
		case <-done:
			stop()
			return
		}
	}
}
func (s *peerSession) park(p *peer.Link, m mediaRequest) bool {
	switch m.HoldSeconds {
	case 30, 60, 180, 300:
	default:
		return false
	}
	s.control.Lock()
	defer s.control.Unlock()
	s.Lock()
	defer s.Unlock()
	if s.stopped || s.p != p || !time.Now().Before(s.expires) || len(m.Selection) != 36 || m.Selection == s.id || m.Selection == s.nextID {
		return false
	}
	s.expires = time.Time{}
	s.holdTicket = m.Selection
	s.holdUntil = time.Now().Add(time.Duration(m.HoldSeconds) * time.Second)
	s.releaseInput()
	return true
}

// alive includes an unauthorised idle socket. Only valid permits operations.
func (s *peerSession) alive(p *peer.Link) bool {
	s.Lock()
	defer s.Unlock()
	return p == s.p && (time.Now().Before(s.expires) || (s.holdTicket != "" && time.Now().Before(s.holdUntil)))
}

func (s *peerSession) valid(p *peer.Link) bool {
	s.Lock()
	defer s.Unlock()
	return p == s.p && time.Now().Before(s.expires)
}
func (s *peerSession) signal(ctx context.Context, h *host, server string, req map[string]json.RawMessage, accounts ...profile) object {
	var args struct {
		ID  string `json:"_0"`
		SDP string `json:"_1"`
	}
	result := h.handle(map[string]json.RawMessage{"status": json.RawMessage("{}")})
	if result["state"] == nil {
		return result
	}
	if raw := req["peerCandidates"]; raw != nil {
		s.Lock()
		defer s.Unlock()
		if json.Unmarshal(raw, &args) != nil {
			return reject("无效请求。")
		}
		selected, expires := s.p, s.expires
		if args.ID == s.nextID && s.pending != nil {
			selected, expires = s.pending, s.nextExpires
		} else if args.ID != s.id {
			return reject("直连协商已结束。")
		}
		if selected == nil || !time.Now().Before(expires) || selected.ApplyBatch(args.SDP) != nil {
			return reject("直连协商已结束。")
		}
		result["state"].(object)["_0"].(object)["peerUpdates"] = selected.CandidateBatch()
		return result
	}
	if raw := req["peerLease"]; raw != nil {
		s.Lock()
		defer s.Unlock()
		if json.Unmarshal(raw, &args) != nil {
			return reject("无效请求。")
		}
		if s.pending != nil && args.ID == s.nextID && time.Now().Before(s.nextExpires) {
			s.nextExpires = time.Now().Add(15 * time.Second)
			return result
		}
		if s.holdTicket != "" && s.p != nil && args.ID == s.holdTicket && time.Now().Before(s.holdUntil) {
			s.holdTicket = ""
			s.expires = time.Now().Add(15 * time.Second)
			return result
		}
		if args.ID != s.id || s.p == nil || !time.Now().Before(s.expires) {
			return reject("直连已结束。")
		}
		s.expires = time.Now().Add(15 * time.Second)
		return result
	}
	if json.Unmarshal(req["peerOffer"], &args) != nil || len(args.ID) != 36 {
		return reject("无效请求。")
	}
	u, e := url.Parse(server)
	if e != nil {
		return reject("服务地址无效。")
	}
	p, e := peer.NewAnswerLink("stun:"+u.Hostname()+":443", args.SDP)
	if e != nil {
		return reject("直连不可用。")
	}
	s.Lock()
	if s.stopped || s.id == args.ID || s.nextID == args.ID || s.holdTicket == args.ID {
		s.Unlock()
		p.Close()
		return reject("直连协商已结束。")
	}
	displaced := s.pending
	s.pending, s.nextID, s.nextExpires = p, args.ID, time.Now().Add(15*time.Second)
	s.Unlock()
	if displaced != nil {
		displaced.Close()
	}
	answer, e := p.Answer(args.SDP)
	s.Lock()
	if e != nil || ctx.Err() != nil || s.pending != p {
		if s.pending == p {
			s.pending = nil
		}
		s.Unlock()
		p.Close()
		return reject("直连不可用。")
	}
	s.Unlock()
	go func() {
		ready := p.Ready(11500)
		s.control.Lock()
		s.Lock()
		owns := s.pending == p
		if owns {
			s.pending = nil
		}
		if !owns || !ready || !time.Now().Before(s.nextExpires) || s.stopped {
			s.Unlock()
			s.control.Unlock()
			p.Close()
			return
		}
		old := s.p
		if old != nil {
			s.releaseInput()
		}
		s.holdTicket = ""
		s.p, s.id, s.expires, s.owner = p, s.nextID, s.nextExpires, h
		s.Unlock()
		s.control.Unlock()
		if old != nil {
			old.Close()
		}
		go s.inputs(h, p)
		s.run(h, p, accounts...)
		s.control.Lock()
		s.Lock()
		if s.p == p {
			s.p = nil
			s.releaseInput()
		}
		s.Unlock()
		s.control.Unlock()
	}()
	result["state"].(object)["_0"].(object)["systemAudio"] = true
	result["state"].(object)["_0"].(object)["peerAnswer"] = answer
	result["state"].(object)["_0"].(object)["backgroundHold"] = true
	result["state"].(object)["_0"].(object)["independentInput"] = true
	result["state"].(object)["_0"].(object)["directRPC"] = len(accounts) == 1
	result["state"].(object)["_0"].(object)["companionPreview"] = len(accounts) == 1
	return result
}

func (s *peerSession) inputs(h *host, p *peer.Link) {
	for s.alive(p) {
		raw, e := p.ReadInput(1200)
		if e != nil {
			return
		}
		if !s.valid(p) || len(raw) == 0 {
			continue
		}
		var a struct {
			ID      string
			Gesture map[string]json.RawMessage
		}
		if json.Unmarshal(raw, &a) != nil || len(a.Gesture) != 1 {
			continue
		}
		allowed := false
		for _, k := range []string{"padRelative", "pointerMove", "click", "scroll", "scrollPixels", "padDrag", "padRotate", "padDouble", "padWheel", "secondaryClick", "spaceSwipe", "manualKey", "manualText"} {
			if a.Gesture[k] != nil {
				allowed = true
				break
			}
		}
		if !allowed {
			continue
		}
		body, _ := json.Marshal(map[string]json.RawMessage{"_0": raw})
		s.control.Lock()
		if !s.valid(p) {
			s.control.Unlock()
			continue
		}
		r := h.handle(map[string]json.RawMessage{"control": body})
		s.control.Unlock()
		var relative struct {
			Kind string `json:"_0"`
		}
		_ = json.Unmarshal(a.Gesture["padRelative"], &relative)
		if a.Gesture["pointerMove"] != nil || relative.Kind == "move" {
			continue
		}
		ack := object{"id": a.ID}
		if err, ok := r["rejected"].(object); ok {
			ack["reason"] = err["_0"]
		}
		b, _ := json.Marshal(ack)
		if p.SendInput(b) != nil {
			return
		}
	}
}

func companionAllowed(req map[string]json.RawMessage) bool {
	var target struct {
		ID string `json:"_0"`
	}
	return len(req) == 1 && json.Unmarshal(req["window"], &target) == nil && target.ID != "" && target.ID != "desktop" && target.ID[0] != '$'
}

func directAllowed(req map[string]json.RawMessage) bool {
	if len(req) != 1 {
		return false
	}
	if req["windows"] != nil || req["clipboard"] != nil {
		return true
	}
	var file struct {
		Packet attachmentPacket `json:"_0"`
	}
	if json.Unmarshal(req["attachment"], &file) == nil && file.Packet.Operation == "write" {
		return true
	}
	var action struct {
		Value struct{ Gesture map[string]json.RawMessage } `json:"_0"`
	}
	return json.Unmarshal(req["control"], &action) == nil && len(action.Value.Gesture) == 1 && action.Value.Gesture["type"] != nil
}

// FFmpeg drives MF on a pipe. A PLI cannot be sent to the process over
// stdin. After loss, wait for the next scheduled independent access unit
// instead of forwarding undecodable deltas or replaying old window pixels.
// Stop suppressing after a bounded interval if a driver ignores the GOP.
type videoRecovery struct{ until, next time.Time }

func (r *videoRecovery) allow(now time.Time, key, requested bool) bool {
	if requested && !now.Before(r.next) {
		r.until = now.Add(350 * time.Millisecond)
		r.next = now.Add(750 * time.Millisecond)
	}
	if key {
		r.until = time.Time{}
	}
	return !now.Before(r.until)
}
