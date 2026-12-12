package fizzy

import (
	"context"
	"errors"
	"fmt"
	"io"
	"sync"
	"time"
)

// storagePhase is how far a storage PUT attempt has got. Phases only advance:
// net/http can report the request written after the answer has arrived (an
// early answer), which must not move the phase back.
type storagePhase int

const (
	phaseConnecting storagePhase = iota
	phaseSending
	phaseAwaiting
	phaseReceiving
)

// The phases as an error names them.
var storagePhaseNames = [...]string{
	phaseConnecting: "connecting to the storage service",
	phaseSending:    "sending the file",
	phaseAwaiting:   "waiting for the storage service to answer",
	phaseReceiving:  "reading the storage service's answer",
}

func (p storagePhase) String() string { return storagePhaseNames[p] }

// storageTimeoutError is why a storage PUT attempt was given up: no bytes
// moved for after while it was in phase (the watchdog's stall), or, with after
// zero, one of the transport's own bounds (dial, TLS handshake, proxy CONNECT)
// lapsed in phase. It is a net.Error whose Timeout is true, and it is neither
// context.Canceled nor context.DeadlineExceeded: the caller cancelled nothing
// and set no deadline. It names no URL.
type storageTimeoutError struct {
	phase    storagePhase
	after    time.Duration
	download bool // a download's hop 2 (download.go), whose phases are named for a GET
}

// The phases of a download's hop 2 as an error names them: a GET sends no file.
var downloadPhaseNames = [...]string{
	phaseConnecting: "connecting to the storage service",
	phaseSending:    "sending the request",
	phaseAwaiting:   "waiting for the storage service to answer",
	phaseReceiving:  "reading the file from the storage service",
}

func (e *storageTimeoutError) phaseName() string {
	if e.download {
		return downloadPhaseNames[e.phase]
	}
	return e.phase.String()
}

func (e *storageTimeoutError) Error() string {
	if e.after > 0 {
		return fmt.Sprintf("stalled: no bytes moved for %s while %s", e.after, e.phaseName())
	}
	return "timed out while " + e.phaseName()
}

func (e *storageTimeoutError) Timeout() bool   { return true }
func (e *storageTimeoutError) Temporary() bool { return true }

// stallWatchdog fails one storage PUT attempt when no bytes move for limit, or
// for connect while it has no connection yet: it cancels the attempt's context
// with a *storageTimeoutError naming the phase.
// Progress re-arms it. Time spent reading the caller's source is not counted
// (pause/resume), so a slow source is never taken for a stalled network: what
// it times is the transport holding bytes without asking for more, or the
// storage service not answering. It runs from before the connection is made
// until the answer's body is closed, and bounds no phase as a whole.
type stallWatchdog struct {
	parent  context.Context
	limit   time.Duration
	connect time.Duration
	cancel  context.CancelCauseFunc

	mu       sync.Mutex
	timer    *time.Timer
	last     time.Time // the last progress, shifted past time spent in the source
	pausedAt time.Time // when the current source read began; zero when none
	phase    storagePhase
	stopped  bool
	download bool // names its phases for a download's hop 2
}

func startStallWatchdog(ctx context.Context, limit, connect time.Duration) (context.Context, *stallWatchdog) {
	hop, cancel := context.WithCancelCause(ctx)
	w := &stallWatchdog{parent: ctx, limit: limit, connect: connect, cancel: cancel, last: time.Now()}
	w.mu.Lock()
	w.timer = time.AfterFunc(w.limitLocked(), w.fire)
	w.mu.Unlock()
	return hop, w
}

// limitLocked is the bound in the current phase: the connect budget, or the
// stall bound if that is shorter, until the attempt has a connection; the
// stall bound after. Called with mu held.
func (w *stallWatchdog) limitLocked() time.Duration {
	if w.phase == phaseConnecting && w.connect > 0 {
		return min(w.limit, w.connect)
	}
	return w.limit
}

// fire runs when the timer lapses. Progress only moves last, so the timer is
// re-armed here for what remains when there was some. A stall is recorded only
// while the caller's context is live: once it is done, its own error stands.
func (w *stallWatchdog) fire() {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.stopped || !w.pausedAt.IsZero() || w.parent.Err() != nil {
		return
	}
	limit := w.limitLocked()
	if remaining := limit - time.Since(w.last); remaining > 0 {
		w.timer.Reset(remaining)
		return
	}
	w.stopped = true
	w.cancel(&storageTimeoutError{phase: w.phase, after: limit, download: w.download})
}

// progress records bytes moving.
func (w *stallWatchdog) progress() {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.last = time.Now()
}

// enter records the attempt reaching phase, which counts as progress. A phase
// it has already passed is ignored.
func (w *stallWatchdog) enter(phase storagePhase) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if phase > w.phase {
		w.phase = phase
		w.last = time.Now()
		// A source read still under way (net/http writing on after an early
		// answer) no longer holds the clock: the answer is what's awaited.
		if phase >= phaseReceiving && !w.pausedAt.IsZero() {
			w.pausedAt = time.Time{}
			if !w.stopped {
				w.timer.Reset(w.limit)
			}
		}
	}
}

// current is the phase the attempt is in.
func (w *stallWatchdog) current() storagePhase {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.phase
}

// pause stops the clock while the caller's source is read. Once the answer has
// arrived the request body no longer holds the attempt up, so a source read
// then (net/http still writing after an early answer) pauses nothing.
func (w *stallWatchdog) pause() {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.phase < phaseReceiving {
		w.pausedAt = time.Now()
	}
}

// hold stops the clock while a download's caller isn't reading its body: in
// any phase, unlike pause, since the body is read once the answer has come.
// Each read resumes it, and holds it again when the read returns.
func (w *stallWatchdog) hold() {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.pausedAt.IsZero() {
		w.pausedAt = time.Now()
	}
}

// timeout is a bound of the transport's own lapsing in the current phase,
// named as the watchdog names its phases.
func (w *stallWatchdog) timeout() *storageTimeoutError {
	w.mu.Lock()
	defer w.mu.Unlock()
	return &storageTimeoutError{phase: w.phase, download: w.download}
}

// resume restarts the clock after a source read: from now when it yielded
// bytes (the transport has just taken them), else from where it stood, less
// the time spent in the source.
func (w *stallWatchdog) resume(yielded bool) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.pausedAt.IsZero() {
		if yielded {
			w.last = time.Now()
		}
		return
	}
	if yielded {
		w.last = time.Now()
	} else {
		w.last = w.last.Add(time.Since(w.pausedAt))
	}
	w.pausedAt = time.Time{}
	if !w.stopped {
		w.timer.Reset(max(w.limitLocked()-time.Since(w.last), 0))
	}
}

// stop ends the watchdog and releases the attempt's context.
func (w *stallWatchdog) stop() {
	w.mu.Lock()
	w.stopped = true
	w.timer.Stop()
	w.mu.Unlock()
	w.cancel(nil)
}

// stalled is the stall that ended the attempt whose context is hop, if one did.
func stalled(hop context.Context) *storageTimeoutError {
	var s *storageTimeoutError
	if errors.As(context.Cause(hop), &s) {
		return s
	}
	return nil
}

// stallSource is the request body as the transport sees it: the clock stops
// while the source is read and restarts when the read returns.
type stallSource struct {
	rc io.ReadCloser
	w  *stallWatchdog
}

func (s *stallSource) Read(p []byte) (n int, err error) {
	s.w.pause()
	defer func() { s.w.resume(n > 0) }()
	return s.rc.Read(p)
}

func (s *stallSource) Close() error { return s.rc.Close() }

// stallAnswer is the answer's body: every byte it delivers is progress.
type stallAnswer struct {
	r io.Reader
	w *stallWatchdog
}

func (a *stallAnswer) Read(p []byte) (int, error) {
	n, err := a.r.Read(p)
	if n > 0 {
		a.w.progress()
	}
	return n, err
}
