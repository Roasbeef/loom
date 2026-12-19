// The egress proxy for network mode "proxy" (protocol-change/137).
//
// The proxy is the jail's only way out. Direct sockets are denied by the
// same layers that deny them under network mode "off" — the seccomp
// filter and the fresh network namespace on Linux, the Seatbelt profile on
// macOS — and in their place the helper runs a CONNECT-only proxy that
// tunnels to the hosts the policy's allowlist names and the deny list does
// not. It runs in the helper, outside the jail, so nothing the payload can
// reach can reconfigure it.
//
// # What it accepts
//
// Exactly one request form: `CONNECT host:port HTTP/1.1`. The port must be
// 443. A plain HTTP request (`GET http://…`), a CONNECT to any other port, a
// malformed request line, and a target the allowlist does not admit are all
// refused with 403 before anything is dialled. Once a tunnel opens the proxy
// copies bytes in both directions and closes each direction on a
// half-close, so TLS and HTTP keep-alive work through it unchanged.
//
// # What it never does
//
// It does not terminate TLS, read a byte inside a tunnel for meaning, inject
// credentials, or log anything about a request beyond the destination and the
// decision. The log line names the host, the port and whether it was
// allowed or denied, and nothing else.

package jail

import (
	"bufio"
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"strings"
	"sync"
	"syscall"
	"time"
)

// egressDialFunc is the shape of the dial the proxy opens to a CONNECT
// target. The default is a guarded net.Dialer; a unit test replaces it with
// one that may reach the loopback, where the target listener lives.
type egressDialFunc func(ctx context.Context, network, addr string) (net.Conn, error)

// EgressConnectPort is the only port a CONNECT may name. HTTPS is 443, and a
// fixed port keeps the proxy from being used to reach arbitrary services on
// an allowlisted name.
const EgressConnectPort = "443"

// egressMaxLine bounds the bytes of one request line. A CONNECT line is
// tens of bytes; anything longer is not a request the proxy is willing to
// parse, and refusing it bounds what a client can make the helper buffer.
const egressMaxLine = 4096

// egressMaxHead bounds the whole request head, the request line and the
// headers after it. A client that never ends its headers is cut off here
// rather than fed into the helper's memory without bound.
const egressMaxHead = 16 * 1024

// EgressDialTimeout bounds how long one CONNECT may wait for the target to
// accept. A target that does not answer is refused rather than held.
const EgressDialTimeout = 10 * time.Second

// EgressMaxTunnels bounds the tunnels one proxy serves at once. A jailed
// process that opens more gets a 503, so the helper's goroutines and
// descriptors stay bounded by the policy rather than by the payload.
const EgressMaxTunnels = 64

// EgressIdleTimeout closes a tunnel that has carried nothing in either
// direction for this long, so an abandoned tunnel does not hold one of the
// bounded slots forever. Any byte in either direction restarts it. It is a
// variable only so a test can shorten it.
var EgressIdleTimeout = 5 * time.Minute

// egressCopyBuf is the copy buffer for one direction of a tunnel. It is
// small on purpose: there are at most two per tunnel and tunnels are
// bounded by EgressMaxTunnels.
const egressCopyBuf = 16 * 1024

// The three refusals the proxy gives. None carries a body.
const (
	statusForbidden   = "403 Forbidden"
	statusUnavailable = "503 Service Unavailable"
	statusBadGateway  = "502 Bad Gateway"
)

// EgressProxy is one execution's CONNECT proxy: its compiled rules, the
// sink for decision lines, and the count of tunnels it is serving.
type EgressProxy struct {
	rules EgressRules
	log   func(line string)

	// dial reaches the target of an admitted CONNECT. It is nil in a proxy
	// the helper serves, which means the guarded dial below: an address that
	// resolved to loopback, link-local, unspecified or multicast is refused.
	// A unit test sets it to an unguarded dialer so an admitted tunnel can be
	// exercised against a listener on the test's own loopback. The self-test
	// never sets it; its admitted target is a name that cannot resolve to a
	// local address, so the production dial refuses it the same way it would
	// for a payload.
	dial egressDialFunc

	// ctx is cancelled by Close, which ends every dial in flight.
	ctx    context.Context
	cancel context.CancelFunc

	// mu guards tunnels and conns: the slots held and every connection of
	// every tunnel, so Close can close them all at once.
	mu      sync.Mutex
	tunnels int
	conns   map[net.Conn]struct{}

	// port is the port a CONNECT may name and the port dialled. It is
	// EgressConnectPort for every proxy the helper serves; a test sets it
	// to a port it owns so an admitted tunnel can be exercised end to end
	// against a listener the test holds.
	port string

	// token is the per-execution credential a client must present as
	// `Proxy-Authorization: Basic` on every CONNECT. The listener is on
	// the host's loopback where any local process can connect, so the
	// allowlist alone does not say who may use it: the payload is the
	// only holder of the token, because the helper puts it in the
	// HTTP_PROXY URL it injects and nowhere else. Empty disables the
	// check, which only a test that exercises the tunnel guts does.
	token string
}

// NewEgressProxy builds a proxy for compiled rules with no client
// authentication. log receives one line per CONNECT decision; nil discards
// them. The caller has already refused the execution for an invalid list, so
// rules is valid here.
//
// Every sidecar the helper starts uses NewEgressProxyWithToken instead: an
// unauthenticated proxy on the loopback would serve any local process while
// the execution runs.
func NewEgressProxy(rules EgressRules, log func(string)) *EgressProxy {
	if log == nil {
		log = func(string) {}
	}
	ctx, cancel := context.WithCancel(context.Background())
	return &EgressProxy{
		rules: rules, log: log, port: EgressConnectPort,
		ctx: ctx, cancel: cancel, conns: map[net.Conn]struct{}{},
	}
}

// NewEgressProxyWithToken builds a sidecar proxy that requires token on
// every CONNECT. The token is minted per execution by newEgressToken and
// reaches the payload only in the injected HTTP_PROXY URL.
func NewEgressProxyWithToken(rules EgressRules, log func(string), token string) *EgressProxy {
	p := NewEgressProxy(rules, log)
	p.token = token
	return p
}

// newEgressToken mints the per-execution proxy credential: 16 random bytes,
// hex encoded, so it prints as plain ASCII inside a URL and carries no
// character a proxy URL or an HTTP header would need to escape. A failure of
// the system entropy source refuses the execution rather than falling back to
// a predictable token.
func newEgressToken() (string, error) {
	buf := make([]byte, 16)
	if _, err := rand.Read(buf); err != nil {
		return "", fmt.Errorf("jail: network mode proxy: mint the proxy token: %w", err)
	}
	return hex.EncodeToString(buf), nil
}

// Serve accepts connections on ln until it is closed, serving each on its
// own goroutine. It returns the listener's Accept error, which for a closed
// listener wraps net.ErrClosed.
func (p *EgressProxy) Serve(ln net.Listener) error {
	for {
		conn, err := ln.Accept()
		if err != nil {
			return err
		}
		if !p.track(conn) {
			// Close was called between the accept and here: the connection
			// belongs to a proxy that is shutting down, so it is not served.
			_ = conn.Close()
			return net.ErrClosed
		}
		go p.handle(conn)
	}
}

// Close ends everything the proxy is serving: every tunnel, every connection
// of a tunnel on either side, and every dial still waiting for a target. It
// is what the sidecar calls when the execution settles, so a tunnel does not
// outlive the execution that opened it. It is safe to call more than once, and
// a connection accepted after it is closed rather than served.
func (p *EgressProxy) Close() error {
	p.cancel()
	p.mu.Lock()
	defer p.mu.Unlock()
	for c := range p.conns {
		_ = c.Close()
	}
	p.conns = map[net.Conn]struct{}{}
	return nil
}

// track adds conn to the set Close will close, and removes it when the
// handler is done with it. It is false when the proxy is already closed.
func (p *EgressProxy) track(conn net.Conn) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.ctx.Err() != nil {
		return false
	}
	p.conns[conn] = struct{}{}
	return true
}

// untrack removes conn from the set Close will close.
func (p *EgressProxy) untrack(conn net.Conn) {
	p.mu.Lock()
	defer p.mu.Unlock()
	delete(p.conns, conn)
}

// EgressDecision is the proxy's one decision line for host. Only the host,
// the port, the verdict and the two list sizes appear: never a header, never
// a body. It is a function so a test can pin the exact text.
func EgressDecision(host string, allowed bool, allowN, denyN int) string {
	verb := "denied"
	if allowed {
		verb = "allowed"
	}
	return fmt.Sprintf("egress-proxy: CONNECT %s:%s %s (allow=%d,deny=%d)",
		host, EgressConnectPort, verb, allowN, denyN)
}

// withPort returns a proxy that dials and accepts port instead of
// EgressConnectPort. Tests only: the helper never changes the port.
func (p *EgressProxy) withPort(port string) *EgressProxy {
	p.port = port
	return p
}

// handle serves one inbound connection: a refused request gets its status
// line and the connection closes, an admitted one is held until its tunnel
// ends.
func (p *EgressProxy) handle(conn net.Conn) {
	defer p.untrack(conn)
	defer conn.Close()
	// A proxy that closed while this connection waited to be handled must
	// not open a tunnel now: the execution it belonged to has settled.
	if p.ctx.Err() != nil {
		return
	}

	target, err := readConnectRequest(conn, p.port, p.token)
	if err != nil {
		// There is no host to name, so the reason is the parse failure and
		// carries nothing the client sent beyond the shape of its request.
		p.log("egress-proxy: refused (" + err.Error() + ")")
		p.refuse(conn, statusForbidden)
		return
	}

	allowed := p.rules.Admits(target)
	p.log(EgressDecision(target, allowed, p.rules.Allow.Len(), p.rules.Deny.Len()))
	if !allowed {
		p.refuse(conn, statusForbidden)
		return
	}

	if !p.acquire() {
		p.refuse(conn, statusUnavailable)
		return
	}
	defer p.release()

	dial := p.dial
	if dial == nil {
		dial = guardedEgressDial
	}
	upstream, err := dial(p.ctx, "tcp", net.JoinHostPort(target, p.port))
	if err != nil {
		// Go wraps a dial failure, the dial guard's refusal included, in an
		// error that names the address the target resolved to. The address is
		// stripped before the line is logged, because a name that resolved to
		// a local or private address is a fact about the host's network and
		// not about the policy; what remains is why the dial failed.
		p.log(fmt.Sprintf("egress-proxy: dial %s:%s failed: %v",
			target, p.port, dialCause(err)))
		p.refuse(conn, statusBadGateway)
		return
	}
	if !p.track(upstream) {
		// The proxy closed while the dial was in flight; the tunnel would
		// belong to no execution.
		_ = upstream.Close()
		return
	}
	defer p.untrack(upstream)
	defer upstream.Close()

	if _, err := io.WriteString(conn, "HTTP/1.1 200 Connection established\r\n\r\n"); err != nil {
		return
	}
	tunnel(conn, upstream)
}

// acquire takes one of the bounded tunnel slots. It is false when the proxy
// is already serving EgressMaxTunnels tunnels.
func (p *EgressProxy) acquire() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.tunnels >= EgressMaxTunnels {
		return false
	}
	p.tunnels++
	return true
}

// release returns a tunnel slot.
func (p *EgressProxy) release() {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.tunnels--
}

// refuse writes a minimal status line and closes the connection.
func (p *EgressProxy) refuse(conn net.Conn, status string) {
	_, _ = io.WriteString(conn, "HTTP/1.1 "+status+
		"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
}

// tunnel copies bytes in both directions. Each direction closes its write
// side on EOF, so a client that shuts down its own write half still reads the
// server's response to the last thing it sent. Either side ending ends the
// tunnel, and so does EgressIdleTimeout with no byte in either direction: an
// abandoned tunnel must not hold one of the bounded slots forever.
func tunnel(a, b net.Conn) {
	// Every byte read on either side refreshes both deadlines, so a tunnel
	// carrying traffic is never cut and only a silent one runs out.
	refresh := func() {
		deadline := time.Now().Add(EgressIdleTimeout)
		_ = a.SetDeadline(deadline)
		_ = b.SetDeadline(deadline)
	}
	refresh()

	var wg sync.WaitGroup
	wg.Add(2)
	relay := func(dst, src net.Conn) {
		defer wg.Done()
		buf := make([]byte, egressCopyBuf)
		for {
			n, err := src.Read(buf)
			if n > 0 {
				refresh()
				if _, werr := dst.Write(buf[:n]); werr != nil {
					break
				}
			}
			if err != nil {
				break
			}
		}

		// A reset or a half-closed peer is the ordinary end of a tunnel and
		// is not an event worth reporting.
		if cw, ok := dst.(interface{ CloseWrite() error }); ok {
			_ = cw.CloseWrite()
		}
	}
	go relay(a, b)
	relay(b, a)
	wg.Wait()
}

// errNoHeaderEnd reports a client that closed before the blank line that
// ends its request headers.
var errNoHeaderEnd = errors.New("request: client closed before the end of the headers")

// readConnectRequest reads the request head and returns the CONNECT target
// host, or an error saying why the request was refused. Every refusal here
// happens before a dial, and none of them reads a body.
func readConnectRequest(conn net.Conn, connPort, token string) (string, error) {
	br := bufio.NewReader(io.LimitReader(conn, egressMaxHead))
	line, err := br.ReadString('\n')
	if err != nil && line == "" {
		return "", fmt.Errorf("request: %w", err)
	}
	if len(line) > egressMaxLine {
		return "", errors.New("request line too long")
	}

	// The request line is split from the right so that the version has to
	// be the last token and the method has to lead. `GET http://… HTTP/1.1`
	// then fails as not a CONNECT rather than as a malformed target.
	line = strings.TrimRight(line, "\r\n")
	if !strings.HasSuffix(line, " HTTP/1.1") {
		return "", errors.New("not an HTTP/1.1 request")
	}
	method, target, ok := strings.Cut(strings.TrimSuffix(line, " HTTP/1.1"), " ")
	if !ok {
		return "", errors.New("not an HTTP/1.1 request")
	}
	if method != "CONNECT" {
		return "", errors.New("only CONNECT is served")
	}

	host, port, err := net.SplitHostPort(target)
	if err != nil {
		return "", fmt.Errorf("target is not host:port")
	}
	if port != connPort {
		return "", fmt.Errorf("port is not %s", connPort)
	}

	// An IP literal is refused as a target, as packages/vmm/ghproxy does:
	// the allowlist is a list of hostnames, so a literal would name an
	// address nobody allowlisted, and a literal that happened to be
	// 127.0.0.1 or a metadata service would put the helper's own network
	// one CONNECT away. The name resolves outside the jail, and the dial
	// guard below judges what it resolved to.
	host = NormalizeHost(host)
	if host == "" {
		return "", errors.New("empty host")
	}
	if net.ParseIP(host) != nil {
		return "", errors.New("target is not a hostname")
	}

	// The header block is consumed and kept only for the one value the
	// proxy reads: the per-execution credential. A client sends its headers
	// and waits for the response before it sends the TLS ClientHello, so
	// they arrive first, and consuming them is what keeps the tunnel
	// byte-aligned.
	if err := checkProxyAuth(br, token); err != nil {
		return "", err
	}
	return host, nil
}

// checkProxyAuth consumes the header block after the request line and
// requires `Proxy-Authorization: Basic` carrying token. Two spellings of
// the credential are accepted, because both are what an HTTP client sends
// for a proxy URL the helper could have written: the password, with any
// username, which is what a client sends for `http://user:<token>@host`
// (the form the helper injects, with the username `loom`), and the username
// with an empty password, which is what the same client sends for the
// passwordless form `http://<token>@host`. Either way the token is compared
// in constant time, and a credential that is neither is refused: a wrong
// token is never accepted under either spelling. An empty token means the
// proxy is the unauthenticated test form and the headers are only consumed.
//
// The refusal reason is a constant sentence; it never quotes the header.
func checkProxyAuth(br *bufio.Reader, token string) error {
	if token == "" {
		return skipHeaders(br)
	}
	const header = "proxy-authorization"
	seen := false
	for {
		line, err := br.ReadString('\n')
		if err != nil {
			return fmt.Errorf("%w: %v", errNoHeaderEnd, err)
		}
		trimmed := strings.TrimRight(line, "\r\n")
		if trimmed == "" {
			if !seen {
				return errors.New("proxy authentication required")
			}
			return nil
		}
		name, value, ok := strings.Cut(trimmed, ":")
		if !ok || !strings.EqualFold(strings.TrimSpace(name), header) {
			continue
		}
		scheme, cred, ok := strings.Cut(strings.TrimSpace(value), " ")
		if !ok || !strings.EqualFold(scheme, "Basic") {
			continue
		}
		if presentsToken(strings.TrimSpace(cred), token) {
			seen = true
		}
	}
}

// presentsToken reports whether a base64 Basic credential carries token. A
// credential that is not valid base64 or that has no colon is not one, and is
// refused without being decoded further.
func presentsToken(cred, token string) bool {
	raw, err := base64.StdEncoding.DecodeString(cred)
	if err != nil {
		return false
	}
	user, pass, ok := strings.Cut(string(raw), ":")
	if !ok {
		return false
	}

	// The comparison runs over the same length either way, so a timing
	// difference cannot say which spelling or how much of the token matched.
	if subtle.ConstantTimeCompare([]byte(pass), []byte(token)) == 1 {
		return true
	}
	return pass == "" && subtle.ConstantTimeCompare([]byte(user), []byte(token)) == 1
}

// guardedEgressDial is the dial the proxy uses to reach a CONNECT target: a
// timeout, and a Control hook that refuses the address the target's name
// resolved to when it is loopback, link-local unicast or multicast,
// unspecified or multicast. Private ranges stay reachable, as they do in
// packages/vmm/ghproxy, so an allowlisted GitHub Enterprise on an office
// network is served. The refusal never quotes the address: the helper's
// stderr is not a place to publish what the host's network looks like.
func guardedEgressDial(ctx context.Context, network, addr string) (net.Conn, error) {
	dialer := net.Dialer{Timeout: EgressDialTimeout, Control: refuseLocalTarget}
	return dialer.DialContext(ctx, network, addr)
}

// dialCause reduces a dial error to the reason underneath it. A net.OpError
// carries the network operation and the resolved address around its cause;
// the cause is kept, and with it the operation's own sentence when that is
// all there is. The address never reaches the helper's log.
func dialCause(err error) error {
	var op *net.OpError
	if errors.As(err, &op) {
		// An OpError with no cause names only its operation; keep the whole
		// error then, since it says "connection refused" and nothing else.
		if op.Err != nil {
			return op.Err
		}
	}
	return err
}

// errEgressLocalTarget is what the dial guard returns for an address it
// refuses. It names the class of address and not the address.
var errEgressLocalTarget = errors.New("egress proxy: refusing to connect to a " +
	"loopback, link-local, unspecified or multicast address")

// refuseLocalTarget is the net.Dialer Control that judges the address a
// target name resolved to. It runs after resolution and before the connect,
// so it is the only place that sees what would actually be dialled.
func refuseLocalTarget(_, address string, _ syscall.RawConn) error {
	host, _, err := net.SplitHostPort(address)
	if err != nil {
		return err
	}
	ip := net.ParseIP(host)
	if ip == nil || ip.IsLoopback() || ip.IsLinkLocalUnicast() ||
		ip.IsLinkLocalMulticast() || ip.IsUnspecified() || ip.IsMulticast() {
		return errEgressLocalTarget
	}
	return nil
}

// skipHeaders consumes the header block after the request line, up to the
// blank line that ends it.
func skipHeaders(br *bufio.Reader) error {
	for {
		line, err := br.ReadString('\n')
		if err != nil {
			return fmt.Errorf("%w: %v", errNoHeaderEnd, err)
		}
		if len(strings.TrimRight(line, "\r\n")) == 0 {
			return nil
		}
	}
}
