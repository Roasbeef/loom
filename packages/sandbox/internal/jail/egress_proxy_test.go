package jail

import (
	"bufio"
	"encoding/base64"
	"io"
	"net"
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

// testProxy is a proxy for allow/deny lists whose decision lines are
// recorded.
func testProxy(t *testing.T, allow, deny []string) (*EgressProxy, *recorder) {
	t.Helper()
	rules, err := CompileEgress(policy.Network{
		Mode: policy.NetworkProxy, Allow: allow, Deny: deny,
	})
	if err != nil {
		t.Fatalf("CompileEgress: %v", err)
	}
	rec := &recorder{}
	return NewEgressProxy(rules, rec.log), rec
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
// the request itself.
func TestEgressProxyRefusesOtherRequests(t *testing.T) {
	cases := []struct {
		name    string
		request string
		logHas  string
	}{
		{"plain GET", "GET http://allowed.example/ HTTP/1.1\r\nHost: allowed.example\r\n\r\n",
			"only CONNECT"},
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

// A proxy with a token serves only a client that presents it: no header, a
// wrong credential and a wrong scheme are all 403 before any host is judged,
// and the right one is served like any other allowed CONNECT.
func TestEgressProxyRequiresTheToken(t *testing.T) {
	token := "0123456789abcdef0123456789abcdef"
	good := "Proxy-Authorization: Basic " +
		base64.StdEncoding.EncodeToString([]byte("loom:"+token))
	cases := []struct {
		name   string
		header string
		want   string
	}{
		{"no header", "", "403"},
		{"wrong password", "Proxy-Authorization: Basic " +
			base64.StdEncoding.EncodeToString([]byte("loom:nope")), "403"},
		{"wrong scheme", "Proxy-Authorization: Bearer " + token, "403"},
		{"correct", good, "200"},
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

// The decision log never carries request content. A credential placed in a
// header, a secret in the target, and a token in a malformed request line
// must all be absent from every line the proxy writes, whatever it decides.
func TestEgressProxyLogNeverCarriesRequestContent(t *testing.T) {
	const secret = "ghp_SECRETTOKEN0123456789"
	requests := []string{
		// Allowed CONNECT with a credential in a header.
		"CONNECT allowed.example:443 HTTP/1.1\r\nProxy-Authorization: Basic " + secret + "\r\n\r\n",
		// Denied CONNECT with a secret in the target.
		"CONNECT " + secret + ".example:443 HTTP/1.1\r\n\r\n",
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
		if lines := rec.all(); strings.Contains(lines, secret) {
			t.Fatalf("the decision log carries request content %q:\n%s", secret, lines)
		}
	}
}
