package jail

import (
	"bufio"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/roasbeef/loom/sandbox/internal/policy"
)

// recorder collects the proxy's decision lines from its goroutines.
type recorder struct {
	mu    sync.Mutex
	lines []string
}

func (r *recorder) log(line string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.lines = append(r.lines, line)
}

func (r *recorder) all() string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return strings.Join(r.lines, "\n")
}

// loopbackDial is the test hook's dial: an ordinary dialer with no guard,
// so an admitted CONNECT can reach a listener the test holds on its own
// loopback. Every proxy the helper serves leaves dial nil and gets the
// guarded one; no production path sets this.
func loopbackDial(ctx context.Context, network, addr string) (net.Conn, error) {
	var d net.Dialer
	return d.DialContext(ctx, network, addr)
}

// testProxy is a proxy for allow/deny lists whose decision lines are
// recorded. Its dial may reach the loopback, because its targets are
// listeners the test holds there; see loopbackDial.
func testProxy(t *testing.T, allow, deny []string) (*EgressProxy, *recorder) {
	t.Helper()
	rules, err := CompileEgress(policy.Network{
		Mode: policy.NetworkProxy, Allow: allow, Deny: deny,
	})
	if err != nil {
		t.Fatalf("CompileEgress: %v", err)
	}
	rec := &recorder{}
	p := NewEgressProxy(rules, rec.log)
	p.dial = loopbackDial
	return p, rec
}

// pipeServer runs p.handle on one end of a pipe and returns the client end
// with the handler's completion signalled.
func pipeServer(p *EgressProxy) (net.Conn, <-chan struct{}) {
	client, server := net.Pipe()
	done := make(chan struct{})
	go func() {
		defer close(done)
		p.handle(server)
	}()
	return client, done
}

// readStatus reads one HTTP status line from conn.
func readStatus(t *testing.T, conn net.Conn) string {
	t.Helper()
	line, err := bufio.NewReader(conn).ReadString('\n')
	if err != nil {
		t.Fatalf("read status: %v", err)
	}
	return strings.TrimRight(line, "\r\n")
}

// A denied host is refused with 403 and nothing is dialled: there is no
// listener for it, so a dial would have failed with 502 instead.
func TestEgressProxyDeniesHostOutsideTheAllowlist(t *testing.T) {
	p, rec := testProxy(t, []string{"allowed.example"}, nil)
	conn, done := pipeServer(p)
	defer conn.Close()

	io.WriteString(conn, "CONNECT other.example:443 HTTP/1.1\r\nHost: other.example:443\r\n\r\n")
	if got := readStatus(t, conn); !strings.HasPrefix(got, "HTTP/1.1 403") {
		t.Fatalf("status = %q, want a 403", got)
	}
	<-done
	if got := rec.all(); got != EgressDecision("other.example", false, 1, 0) {
		t.Fatalf("decision lines = %q, want exactly the one denial", got)
	}
}

// The deny list wins over the allowlist, case and one trailing dot fold,
// and the denial still names the host.
func TestEgressProxyDenyWinsOverAllow(t *testing.T) {
	p, rec := testProxy(t, []string{"*.example.com"}, []string{"bad.example.com"})
	conn, done := pipeServer(p)
	defer conn.Close()

	io.WriteString(conn, "CONNECT BAD.Example.COM.:443 HTTP/1.1\r\n\r\n")
	if got := readStatus(t, conn); !strings.HasPrefix(got, "HTTP/1.1 403") {
		t.Fatalf("status = %q, want a 403", got)
	}
	<-done
	if got := rec.all(); got != EgressDecision("bad.example.com", false, 1, 1) {
		t.Fatalf("decision lines = %q, want one denial of the normalised host", got)
	}
}

// An admitted host gets its 200 and a byte-for-byte tunnel, and the
// proxy dials the host from the helper, not from the jail: the target is a
// listener the test holds on the host's loopback.
func TestEgressProxyTunnelsAnAllowedHost(t *testing.T) {
	target, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Skipf("no loopback listener: %v", err)
	}
	defer target.Close()
	_, port, _ := net.SplitHostPort(target.Addr().String())
	go func() {
		c, err := target.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		buf := make([]byte, 5)
		if _, err := io.ReadFull(c, buf); err != nil || string(buf) != "hello" {
			t.Errorf("target read %q (%v), want %q", buf, err, "hello")
		}
		io.WriteString(c, "goodbye")
	}()

	p, rec := testProxy(t, []string{"localhost"}, nil)
	p.withPort(port)
	conn, done := pipeServer(p)
	defer conn.Close()

	io.WriteString(conn, "CONNECT localhost:"+port+" HTTP/1.1\r\nHost: localhost\r\n\r\n")
	status, err := bufio.NewReader(conn).ReadString('\n')
	if err != nil || !strings.HasPrefix(status, "HTTP/1.1 200") {
		t.Fatalf("status = %q (%v), want a 200", status, err)
	}
	io.WriteString(conn, "hello")
	buf := make([]byte, 7)
	conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	if _, err := io.ReadFull(conn, buf); err != nil || string(buf) != "goodbye" {
		t.Fatalf("tunnel answer = %q (%v), want %q", buf, err, "goodbye")
	}
	conn.Close()
	<-done
	if got := rec.all(); got != EgressDecision("localhost", true, 1, 0) {
		t.Fatalf("decision lines = %q, want exactly the one allowance", got)
	}
}

// A request that is not CONNECT on 443 is refused before any decision is
// made about a host, and the log carries the shape of the request and not
// the request itself. An IP literal as the target is refused the same way,
// as ghproxy refuses it: the allowlist is a list of names.
func TestEgressProxyRefusesOtherRequests(t *testing.T) {
	cases := []struct {
		name    string
		request string
		logHas  string
	}{
		{"plain GET", "GET http://allowed.example/ HTTP/1.1\r\nHost: allowed.example\r\n\r\n",
			"only CONNECT"},
		{"CONNECT to an IPv4 literal", "CONNECT 127.0.0.1:443 HTTP/1.1\r\n\r\n",
			"not a hostname"},
		{"CONNECT to an IPv6 literal", "CONNECT [::1]:443 HTTP/1.1\r\n\r\n",
			"not a hostname"},
		{"absolute-form GET on 443", "GET http://allowed.example:443/ HTTP/1.1\r\n\r\n",
			"only CONNECT"},
		{"CONNECT to port 80", "CONNECT allowed.example:80 HTTP/1.1\r\n\r\n", "port is not 443"},
		{"CONNECT to port 8443", "CONNECT allowed.example:8443 HTTP/1.1\r\n\r\n",
			"port is not 443"},
		{"HTTP/1.0", "CONNECT allowed.example:443 HTTP/1.0\r\n\r\n", "not an HTTP/1.1 request"},
		{"no version", "CONNECT allowed.example:443\r\n\r\n", "not an HTTP/1.1 request"},
		{"target without a port", "CONNECT allowed.example HTTP/1.1\r\n\r\n", "not host:port"},
		{"target with a scheme", "CONNECT http://allowed.example:443 HTTP/1.1\r\n\r\n",
			"not host:port"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			p, rec := testProxy(t, []string{"allowed.example"}, nil)
			conn, done := pipeServer(p)
			defer conn.Close()
			io.WriteString(conn, tc.request)
			if got := readStatus(t, conn); !strings.HasPrefix(got, "HTTP/1.1 403") {
				t.Fatalf("status = %q, want a 403", got)
			}
			<-done
			if got := rec.all(); !strings.Contains(got, tc.logHas) {
				t.Fatalf("decision lines = %q, want them to say %q", got, tc.logHas)
			}
			lines := rec.all()
			if strings.Contains(lines, "allowed") || strings.Contains(lines, "Host:") {
				t.Fatalf("the refusal log carries request content: %q", lines)
			}
		})
	}
}

// A request line past the bound is refused without being parsed, so a
// client cannot make the helper buffer an arbitrary request.
func TestEgressProxyRefusesAnOversizeRequestLine(t *testing.T) {
	p, _ := testProxy(t, []string{"*"}, nil)
	conn, done := pipeServer(p)
	defer conn.Close()

	long := "CONNECT " + strings.Repeat("a", egressMaxLine) + ":443 HTTP/1.1\r\n\r\n"
	io.WriteString(conn, long)
	if got := readStatus(t, conn); !strings.HasPrefix(got, "HTTP/1.1 403") {
		t.Fatalf("status = %q, want a 403", got)
	}
	<-done
}

// A client that closes before it ends its headers is refused, and the
// handler returns rather than waiting on a closed pipe.
func TestEgressProxyRefusesATruncatedHeaderBlock(t *testing.T) {
	p, _ := testProxy(t, []string{"*"}, nil)
	client, server := net.Pipe()
	done := make(chan struct{})
	go func() {
		defer close(done)
		p.handle(server)
	}()
	io.WriteString(client, "CONNECT allowed.example:443 HTTP/1.1\r\nHost: x\r\n")
	client.Close()
	<-done
}

// The decision line carries the host, the fixed port, the verdict and the
// two list sizes, and nothing else can get into it.
func TestEgressDecisionText(t *testing.T) {
	if got := EgressDecision("api.example.com", true, 3, 1); got !=
		"egress-proxy: CONNECT api.example.com:443 allowed (allow=3,deny=1)" {
		t.Fatalf("decision = %q", got)
	}
	if got := EgressDecision("evil.example", false, 3, 1); got !=
		"egress-proxy: CONNECT evil.example:443 denied (allow=3,deny=1)" {
		t.Fatalf("decision = %q", got)
	}
}

// A tunnel relays each direction and closes the far side's write half
// when the near side ends, so a client that half-closes still receives what
// the target sends afterwards. That is what an HTTP client that finishes
// its request body and a TLS shutdown both need. Both ends are real TCP
// sockets, because a net.Pipe end has no CloseWrite to forward.
func TestTunnelRelaysBothDirectionsAndHonoursHalfClose(t *testing.T) {
	target, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Skipf("no loopback listener: %v", err)
	}
	defer target.Close()
	go func() {
		c, err := target.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		body, err := io.ReadAll(c)
		if err != nil || string(body) != "hello" {
			t.Errorf("target read %q (%v), want %q", body, err, "hello")
		}
		io.WriteString(c, "goodbye")
	}()

	// The jail side of the tunnel is a TCP pair so the client can half-close
	// its write half and keep reading.
	jailListener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Skipf("no loopback listener: %v", err)
	}
	defer jailListener.Close()
	client, err := net.Dial("tcp", jailListener.Addr().String())
	if err != nil {
		t.Fatalf("dial jail side: %v", err)
	}
	defer client.Close()
	proxySide, err := jailListener.Accept()
	if err != nil {
		t.Fatalf("accept jail side: %v", err)
	}
	defer proxySide.Close()
	upstream, err := net.Dial("tcp", target.Addr().String())
	if err != nil {
		t.Fatalf("dial target: %v", err)
	}
	defer upstream.Close()

	tunneled := make(chan struct{})
	go func() {
		defer close(tunneled)
		tunnel(proxySide, upstream)
	}()

	if _, err := io.WriteString(client, "hello"); err != nil {
		t.Fatalf("write: %v", err)
	}
	if err := client.(*net.TCPConn).CloseWrite(); err != nil {
		t.Fatalf("half-close: %v", err)
	}
	buf := make([]byte, 7)
	client.SetReadDeadline(time.Now().Add(5 * time.Second))
	if _, err := io.ReadFull(client, buf); err != nil || string(buf) != "goodbye" {
		t.Fatalf("answer after half-close = %q (%v), want %q", buf, err, "goodbye")
	}
	select {
	case <-tunneled:
	case <-time.After(5 * time.Second):
		t.Fatal("tunnel did not end after both sides closed")
	}
}

// A closed client side ends the tunnel rather than leaving a goroutine
// blocked on it.
func TestTunnelEndsWhenOneSideCloses(t *testing.T) {
	a, b := net.Pipe()
	b.Close()
	tunneled := make(chan struct{})
	go func() {
		defer close(tunneled)
		tunnel(a, b)
	}()
	select {
	case <-tunneled:
	case <-time.After(5 * time.Second):
		t.Fatal("tunnel did not end when one side was closed")
	}
}

// An idle tunnel is closed when EgressIdleTimeout passes with no byte in
// either direction, so it releases its slot; a tunnel that carries a byte
// after the idle deadline restarts the clock and stays open.
func TestTunnelClosesWhenIdle(t *testing.T) {
	old := EgressIdleTimeout
	EgressIdleTimeout = 150 * time.Millisecond
	t.Cleanup(func() { EgressIdleTimeout = old })

	// The relay is exercised as the proxy and its relay both use it: between
	// a real TCP pair, so deadlines are honoured.
	jailListener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Skipf("no loopback listener: %v", err)
	}
	defer jailListener.Close()
	target, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Skipf("no loopback listener: %v", err)
	}
	defer target.Close()

	openTunnel := func() (client net.Conn, upstream net.Conn, done <-chan struct{}) {
		t.Helper()
		client, err = net.Dial("tcp", jailListener.Addr().String())
		if err != nil {
			t.Fatalf("dial jail side: %v", err)
		}
		proxySide, err := jailListener.Accept()
		if err != nil {
			t.Fatalf("accept jail side: %v", err)
		}
		upstream, err = net.Dial("tcp", target.Addr().String())
		if err != nil {
			t.Fatalf("dial target: %v", err)
		}
		finished := make(chan struct{})
		go func() {
			defer close(finished)
			tunnel(proxySide, upstream)
		}()
		return client, upstream, finished
	}

	// Idle: no byte in either direction.
	client, upstream, done := openTunnel()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("an idle tunnel was not closed")
	}
	client.Close()
	upstream.Close()

	// Active: a byte every so often keeps the tunnel open past the original
	// idle deadline, and closing the client still ends it.
	client, upstream, done = openTunnel()
	targetSide, err := target.Accept()
	if err != nil {
		t.Fatalf("accept target: %v", err)
	}
	defer targetSide.Close()
	stop := make(chan struct{})
	go func() {
		for {
			select {
			case <-stop:
				return
			case <-time.After(50 * time.Millisecond):
				if _, err := client.Write([]byte("x")); err != nil {
					return
				}
			}
		}
	}()
	select {
	case <-done:
		close(stop)
		t.Fatal("an active tunnel was closed as idle")
	case <-time.After(400 * time.Millisecond):
	}
	close(stop)
	client.Close()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("the tunnel did not end after the client closed")
	}
}

// A proxy with a token serves only a client that presents it: no header,
// a wrong credential and a wrong scheme are all 403 before any host is judged,
// and the right one is served like any other allowed CONNECT. Both spellings
// a client sends are accepted, the token as the password under any username
// (what `http://user:<token>@host` produces) and the token as the username
// with an empty password (what the passwordless `http://<token>@host`
// produces); a wrong token is refused under either.
func TestEgressProxyRequiresTheToken(t *testing.T) {
	token := "0123456789abcdef0123456789abcdef"
	basic := func(user, pass string) string {
		return "Proxy-Authorization: Basic " +
			base64.StdEncoding.EncodeToString([]byte(user+":"+pass))
	}
	cases := []struct {
		name   string
		header string
		want   string
	}{
		{"no header", "", "403"},
		{"wrong password", basic("loom", "nope"), "403"},
		{"wrong username with empty password", basic("nope", ""), "403"},
		{"token as username beside a wrong password", basic(token, "x"), "403"},
		{"wrong scheme", "Proxy-Authorization: Bearer " + token, "403"},
		{"not base64", "Proxy-Authorization: Basic !!!" + token, "403"},
		{"token as password under the helper's username", basic("loom", token), "200"},
		{"token as password under any username", basic("someone", token), "200"},
		{"token as username with an empty password", basic(token, ""), "200"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			target, err := net.Listen("tcp", "127.0.0.1:0")
			if err != nil {
				t.Skipf("no loopback listener: %v", err)
			}
			defer target.Close()
			_, port, _ := net.SplitHostPort(target.Addr().String())
			go func() {
				c, err := target.Accept()
				if err == nil {
					c.Close()
				}
			}()
			rules, err := CompileEgress(policy.Network{
				Mode: policy.NetworkProxy, Allow: []string{"localhost"},
			})
			if err != nil {
				t.Fatalf("CompileEgress: %v", err)
			}
			p := NewEgressProxyWithToken(rules, nil, token).withPort(port)
			p.dial = loopbackDial
			conn, done := pipeServer(p)
			defer conn.Close()
			req := "CONNECT localhost:" + port + " HTTP/1.1\r\n"
			if tc.header != "" {
				req += tc.header + "\r\n"
			}
			req += "\r\n"
			io.WriteString(conn, req)
			if got := readStatus(t, conn); !strings.HasPrefix(got, "HTTP/1.1 "+tc.want) {
				t.Fatalf("status = %q, want a %s", got, tc.want)
			}
			conn.Close()
			if tc.want == "200" {
				<-done
			}
		})
	}
}

// The token a sidecar mints is long enough to be unguessable and differs
// between executions, so a credential copied out of one execution's
// environment is worthless against the next.
func TestEgressTokenIsRandomPerExecution(t *testing.T) {
	a, err := newEgressToken()
	if err != nil {
		t.Fatalf("newEgressToken: %v", err)
	}
	b, err := newEgressToken()
	if err != nil {
		t.Fatalf("newEgressToken: %v", err)
	}
	if len(a) != 32 {
		t.Fatalf("token length = %d, want 32 hex characters", len(a))
	}
	if a == b {
		t.Fatalf("two executions got the same token %q", a)
	}
}

// The decision log never carries request content: a credential placed in a
// header, a secret in a request path, and a token in a malformed request
// line are all absent from every line the proxy writes. The target host is
// not request content in this sense; the decision line names it by design,
// so a CONNECT whose target carries a secret is a decision about that host
// and is not in this list. The check is case-insensitive, because the log
// lowercases a host and a mixed-case secret would otherwise pass unseen.
func TestEgressProxyLogNeverCarriesRequestContent(t *testing.T) {
	const secret = "ghp_SECRETTOKEN0123456789"
	requests := []string{
		// CONNECT with a credential in a header.
		"CONNECT allowed.example:443 HTTP/1.1\r\nProxy-Authorization: Basic " + secret + "\r\n\r\n",
		// A plain request with the secret in its path.
		"GET /" + secret + " HTTP/1.1\r\nHost: allowed.example\r\n\r\n",
		// A secret embedded in a malformed target.
		"CONNECT allowed.example:" + secret + " HTTP/1.1\r\n\r\n",
	}
	for _, req := range requests {
		p, rec := testProxy(t, []string{"allowed.example"}, nil)
		conn, done := pipeServer(p)
		io.WriteString(conn, req)
		// Drain the status line so the handler has written its line.
		bufio.NewReader(conn).ReadString('\n')
		<-done
		conn.Close()
		if lines := rec.all(); strings.Contains(strings.ToLower(lines),
			strings.ToLower(secret)) {
			t.Fatalf("the decision log carries request content %q:\n%s", secret, lines)
		}
	}
}

// The host-side dial refuses the addresses ghproxy refuses: a target whose
// name resolves to loopback, link-local, unspecified or multicast is not
// connected to, and the refusal never quotes the address. A private address
// stays reachable, as it does for a GitHub Enterprise on an office network.
func TestRefuseLocalTarget(t *testing.T) {
	refused := []string{
		"127.0.0.1:443", "127.8.8.8:443", "[::1]:443",
		"169.254.169.254:443", "[fe80::1]:443", "0.0.0.0:443",
		"224.0.0.1:443", "[ff02::1]:443",
	}
	for _, addr := range refused {
		if err := refuseLocalTarget("tcp4", addr, nil); err != errEgressLocalTarget {
			t.Errorf("refuseLocalTarget(%q) = %v, want the local-target refusal", addr, err)
		}
	}
	allowed := []string{
		"10.1.2.3:443", "172.16.5.4:443", "192.168.1.1:443",
		"93.184.216.34:443", "[2606:2800:220:1:248:1893:25c8:1946]:443",
	}
	for _, addr := range allowed {
		if err := refuseLocalTarget("tcp4", addr, nil); err != nil {
			t.Errorf("refuseLocalTarget(%q) = %v, want it dialled", addr, err)
		}
	}
	if got := errEgressLocalTarget.Error(); strings.Contains(got, "127.") {
		t.Fatalf("the refusal text quotes an address: %q", got)
	}
	if err := refuseLocalTarget("tcp", "nonsense", nil); err == nil {
		t.Fatal("a malformed address was accepted")
	}
}

// The guarded dial itself, not only its Control hook, refuses an allowlisted
// name that resolves to the loopback and answers 502 rather than tunnelling
// to a listener the test holds there. This is the production path: no hook is
// set, exactly as the helper serves it.
func TestEgressProxyGuardedDialRefusesLoopback(t *testing.T) {
	target, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Skipf("no loopback listener: %v", err)
	}
	defer target.Close()
	_, port, _ := net.SplitHostPort(target.Addr().String())
	go func() {
		if c, err := target.Accept(); err == nil {
			c.Close()
		}
	}()

	rules, err := CompileEgress(policy.Network{
		Mode: policy.NetworkProxy, Allow: []string{"localhost"},
	})
	if err != nil {
		t.Fatalf("CompileEgress: %v", err)
	}
	p := NewEgressProxy(rules, nil).withPort(port)
	conn, done := pipeServer(p)
	defer conn.Close()
	io.WriteString(conn, "CONNECT localhost:"+port+" HTTP/1.1\r\n\r\n")
	if got := readStatus(t, conn); !strings.HasPrefix(got, "HTTP/1.1 502") {
		t.Fatalf("status = %q, want a 502 for a refused local address", got)
	}
	<-done
}

// serveSidecarProxy serves a sidecar's proxy on a loopback listener the test
// holds and returns it beside a sidecar carrying that listener's port and the
// token, so the sidecar's Env is the URL the helper would inject. It stands in
// for the listener a platform's startEgressListener starts. dialTo is the
// address the proxy's test hook carries every CONNECT target to, a listener
// the test holds on the loopback that the guarded dial would refuse.
func serveSidecarProxy(t *testing.T, allow []string, dialTo string) (*EgressProxy, *EgressSidecar) {
	t.Helper()
	rules, err := CompileEgress(policy.Network{Mode: policy.NetworkProxy, Allow: allow})
	if err != nil {
		t.Fatalf("CompileEgress: %v", err)
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Skipf("no loopback listener: %v", err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	_, port, _ := net.SplitHostPort(ln.Addr().String())
	token, err := newEgressToken()
	if err != nil {
		t.Fatalf("newEgressToken: %v", err)
	}
	p := NewEgressProxyWithToken(rules, nil, token)
	p.dial = func(ctx context.Context, _, _ string) (net.Conn, error) {
		return loopbackDial(ctx, "tcp", dialTo)
	}
	go func() { _ = p.Serve(ln) }()
	t.Cleanup(func() { _ = p.Close() })
	return p, &EgressSidecar{port: port, token: token}
}

// envProxyURL reads the HTTPS_PROXY value out of a sidecar's Env.
func envProxyURL(t *testing.T, s *EgressSidecar) *url.URL {
	t.Helper()
	for _, kv := range s.Env() {
		if strings.HasPrefix(kv, "HTTPS_PROXY=") {
			u, err := url.Parse(strings.TrimPrefix(kv, "HTTPS_PROXY="))
			if err != nil {
				t.Fatalf("parse the injected proxy URL: %v", err)
			}
			return u
		}
	}
	t.Fatal("Env carries no HTTPS_PROXY")
	return nil
}

// A real HTTP client works with the URL the helper injects. Go's
// http.Transport, configured from EgressSidecar.Env the way a tool reads
// HTTPS_PROXY from its environment, turns that URL into the credential the
// proxy accepts, and an HTTPS request to an allowlisted host crosses the
// tunnel. The same client with a wrong token in the URL gets a 403 before any
// host is judged. The pipe tests write the header by hand; this is the proof
// that the URL form and the proxy's authentication agree through a client that
// composes the header itself.
func TestEgressProxyServesARealClientWithTheSidecarURL(t *testing.T) {
	// The target is a TLS server the test holds on its loopback. It carries a
	// throwaway certificate generated by this test, and the test client trusts
	// that certificate alone, through its own root pool: verification stays on,
	// the client trusts nothing of the system's, and what is under test is
	// the tunnel and not the certificate.
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		io.WriteString(w, "through the proxy")
	})}
	defer srv.Close()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Skipf("no loopback listener: %v", err)
	}
	cert := testCert(t)
	tlsLn := tls.NewListener(ln, &tls.Config{Certificates: []tls.Certificate{cert}})
	go func() { _ = srv.Serve(tlsLn) }()

	// roots holds only the throwaway certificate, so the client verifies the
	// target against it exactly as it would verify a real one.
	roots := x509.NewCertPool()
	leaf, err := x509.ParseCertificate(cert.Certificate[0])
	if err != nil {
		t.Fatalf("parse the test certificate: %v", err)
	}
	roots.AddCert(leaf)

	_, sidecar := serveSidecarProxy(t, []string{"allowed.example"}, ln.Addr().String())
	proxyURL := envProxyURL(t, sidecar)
	if user := proxyURL.User.Username(); user != EgressProxyUsername {
		t.Fatalf("the injected URL's username = %q, want %q", user, EgressProxyUsername)
	}

	// client is a real HTTP client over the given proxy URL.
	client := func(u *url.URL) *http.Client {
		return &http.Client{
			Timeout: 10 * time.Second,
			Transport: &http.Transport{
				Proxy:           http.ProxyURL(u),
				TLSClientConfig: &tls.Config{RootCAs: roots},
			},
		}
	}

	res, err := client(proxyURL).Get("https://allowed.example/")
	if err != nil {
		t.Fatalf("a real client could not use the injected proxy URL: %v", err)
	}
	body, _ := io.ReadAll(res.Body)
	res.Body.Close()
	if res.StatusCode != 200 || string(body) != "through the proxy" {
		t.Fatalf("through the tunnel got %d %q, want 200 with the body", res.StatusCode, body)
	}

	// The same URL with the token corrupted: the proxy must refuse the
	// CONNECT before it judges the host.
	bad := *proxyURL
	bad.User = url.UserPassword(EgressProxyUsername, "not-the-token")
	res, err = client(&bad).Get("https://allowed.example/")
	if res != nil {
		res.Body.Close()
	}
	if err == nil {
		t.Fatal("a client with a wrong token was served")
	}
	// Go's transport reports a refused CONNECT as the proxy's status text.
	if !strings.Contains(err.Error(), "Forbidden") && !strings.Contains(err.Error(), "403") {
		t.Fatalf("the wrong token's refusal did not come from the proxy: %v", err)
	}
}

// testCert is a throwaway self-signed certificate for the real-client test's
// TLS target. It is generated per test and never leaves the test process.
func testCert(t *testing.T) tls.Certificate {
	t.Helper()
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("generate a key: %v", err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "allowed.example"},
		DNSNames:     []string{"allowed.example"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(time.Hour),
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &priv.PublicKey, priv)
	if err != nil {
		t.Fatalf("create a certificate: %v", err)
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: priv}
}

// Close ends an admitted tunnel from the proxy's side: after Close the
// client end of the tunnel reads EOF or an error promptly, so no tunnel
// outlives the execution that opened it. The client presents the sidecar's
// credential the way an HTTP client does, and the proxy is served on a real
// loopback listener, which is the shape the sidecar gives it.
func TestEgressProxyCloseEndsOpenTunnels(t *testing.T) {
	// quiet is the CONNECT target: it accepts and says nothing, so the
	// tunnel stays open until the proxy is closed.
	quiet, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Skipf("no loopback listener: %v", err)
	}
	defer quiet.Close()
	go func() {
		for {
			c, err := quiet.Accept()
			if err != nil {
				return
			}
			defer c.Close()
		}
	}()

	p, sidecar := serveSidecarProxy(t, []string{"allowed.example"}, quiet.Addr().String())
	conn, err := net.Dial("tcp", sidecar.Addr())
	if err != nil {
		t.Fatalf("dial the proxy: %v", err)
	}
	defer conn.Close()
	u := envProxyURL(t, sidecar)
	pass, _ := u.User.Password()
	req := "CONNECT allowed.example:443 HTTP/1.1\r\nHost: allowed.example\r\n" +
		"Proxy-Authorization: Basic " +
		base64.StdEncoding.EncodeToString([]byte(u.User.Username()+":"+pass)) +
		"\r\n\r\n"
	if _, err := io.WriteString(conn, req); err != nil {
		t.Fatalf("send CONNECT: %v", err)
	}
	if got := readStatus(t, conn); !strings.HasPrefix(got, "HTTP/1.1 200") {
		t.Fatalf("status = %q, want the tunnel open", got)
	}

	if err := p.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}

	// A closed tunnel is an EOF or an error on the client, and it arrives
	// well before the read deadline, which is only here to fail the test
	// rather than hang it.
	_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	buf := make([]byte, 1)
	if n, err := conn.Read(buf); n > 0 || err == nil {
		t.Fatalf("after Close the tunnel read %d bytes (%v), want EOF or an error", n, err)
	} else if ne, ok := err.(net.Error); ok && ne.Timeout() {
		t.Fatalf("the tunnel stayed open after Close: %v", err)
	}
}

// A refused dial never puts the address a target resolved to into the
// decision log. Go wraps the dial guard's refusal in an error that names the
// resolved address, so the proxy strips it; the logged line names the host the
// client asked for and the reason, and not the address behind it.
func TestEgressProxyDialLogNeverNamesTheResolvedAddress(t *testing.T) {
	rules, err := CompileEgress(policy.Network{
		Mode: policy.NetworkProxy, Allow: []string{"localhost"},
	})
	if err != nil {
		t.Fatalf("CompileEgress: %v", err)
	}
	rec := &recorder{}
	// The guarded dial: no hook, so localhost resolves to the loopback and the
	// dial guard refuses it.
	p := NewEgressProxy(rules, rec.log)
	conn, done := pipeServer(p)
	io.WriteString(conn, "CONNECT localhost:443 HTTP/1.1\r\n\r\n")
	if got := readStatus(t, conn); !strings.HasPrefix(got, "HTTP/1.1 502") {
		t.Fatalf("status = %q, want a 502", got)
	}
	<-done
	conn.Close()

	lines := rec.all()
	if !strings.Contains(lines, "dial localhost:443 failed") {
		t.Fatalf("the log does not name the dial: %q", lines)
	}
	for _, address := range []string{"127.0.0.1", "[::1]", "::1"} {
		if strings.Contains(lines, address) {
			t.Fatalf("the dial log names the resolved address %s: %q", address, lines)
		}
	}
}
