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
	"time"
)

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

	mu      sync.Mutex
	tunnels int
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
	return &EgressProxy{rules: rules, log: log, port: EgressConnectPort}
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
		go p.handle(conn)
	}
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
	defer conn.Close()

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

	dialer := net.Dialer{Timeout: EgressDialTimeout}
	upstream, err := dialer.DialContext(context.Background(), "tcp",
		net.JoinHostPort(target, p.port))
	if err != nil {
		p.log(fmt.Sprintf("egress-proxy: dial %s:%s failed: %v",
			target, p.port, err))
		p.refuse(conn, statusBadGateway)
		return
	}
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
	host = NormalizeHost(host)
	if host == "" {
		return "", errors.New("empty host")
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
// requires `Proxy-Authorization: Basic` carrying token as the password (the
// username is ignored, as curl and Go send it). token is compared in constant
// time. An empty token means the proxy is the unauthenticated test form and
// the headers are only consumed.
//
// The refusal reason is a constant sentence; it never quotes the header.
func checkProxyAuth(br *bufio.Reader, token string) error {
	if token == "" {
		return skipHeaders(br)
	}
	const header = "proxy-authorization"
	seen := false
	want := base64.StdEncoding.EncodeToString([]byte("loom:" + token))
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
		if subtle.ConstantTimeCompare([]byte(strings.TrimSpace(cred)), []byte(want)) == 1 {
			seen = true
		}
	}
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
