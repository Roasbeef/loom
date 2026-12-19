package jail

import (
	"bufio"
	"io"
	"net"
	"os"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/roasbeef/loom/sandbox/internal/policy"
)

// dialProxy is what the relay does for one connection: carry a TCP
// connection to the proxy's AF_UNIX socket and copy both ways.
func relayOne(inbound net.Conn, socket string) {
	defer inbound.Close()
	upstream, err := net.Dial("unix", socket)
	if err != nil {
		return
	}
	defer upstream.Close()
	tunnel(inbound, upstream)
}

// The relay carries a CONNECT from a TCP client to the proxy's AF_UNIX
// socket and the proxy's answer back, which is the whole path a proxy jail
// takes on Linux: payload, relay, unix socket, proxy outside the jail.
func TestRelayCarriesAConnectToTheProxySocket(t *testing.T) {
	rules, err := CompileEgress(policy.Network{
		Mode: policy.NetworkProxy, Allow: []string{"allowed.example"},
	})
	if err != nil {
		t.Fatalf("CompileEgress: %v", err)
	}
	// The socket path must fit the AF_UNIX limit of about a hundred bytes,
	// which a long test temp directory can exceed, so it is a short relative
	// path in the test's own working directory: the test measures the relay
	// and not the limit.
	socket := "./loom-relay-test-" + strconv.Itoa(os.Getpid()) + ".sock"
	os.Remove(socket)
	defer os.Remove(socket)
	ln, err := net.Listen("unix", socket)
	if err != nil {
		t.Skipf("no unix sockets in this environment: %v", err)
	}
	p := NewEgressProxy(rules, nil)
	go func() { _ = p.Serve(ln) }()
	defer ln.Close()

	relay, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Skipf("no loopback listener: %v", err)
	}
	defer relay.Close()
	go func() {
		for {
			c, err := relay.Accept()
			if err != nil {
				return
			}
			go relayOne(c, socket)
		}
	}()

	conn, err := net.Dial("tcp", relay.Addr().String())
	if err != nil {
		t.Fatalf("dial relay: %v", err)
	}
	defer conn.Close()
	io.WriteString(conn, "CONNECT denied.example:443 HTTP/1.1\r\n\r\n")
	line, err := bufio.NewReader(conn).ReadString('\n')
	if err != nil || !strings.Contains(line, " 403 ") {
		t.Fatalf("through the relay the proxy answered %q (%v), want a 403", line, err)
	}
}

// RunEgressRelay is the same relay as a listener that runs until it is
// closed; it reports a listener it cannot start rather than running on.
func TestRunEgressRelayRefusesAnAddressItCannotListenOn(t *testing.T) {
	held, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Skipf("no loopback listener: %v", err)
	}
	defer held.Close()
	done := make(chan error, 1)
	go func() { done <- RunEgressRelay(held.Addr().String(), "/nonexistent.sock") }()
	select {
	case err := <-done:
		if err == nil || !strings.Contains(err.Error(), "listen") {
			t.Fatalf("relay on a held port returned %v, want a listen error", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("relay did not report the held port")
	}
}

// The relay role reads exactly two flags and refuses anything else, so a
// relay never carries traffic to an address nobody chose.
func TestEgressRelayArgsAreStrict(t *testing.T) {
	listen, connect, err := egressRelayArgs([]string{
		EgressRelayListen, "127.0.0.1:40000", EgressRelayConnect, "/x/sock"})
	if err != nil || listen != "127.0.0.1:40000" || connect != "/x/sock" {
		t.Fatalf("args = %q, %q, %v", listen, connect, err)
	}
	for _, bad := range [][]string{
		nil,
		{EgressRelayListen, "127.0.0.1:1"},
		{EgressRelayConnect, "/x"},
		{EgressRelayListen},
		{EgressRelayListen, "a", "--other", "b"},
		{EgressRelayListen, "a", EgressRelayListen, "b"},
	} {
		if _, _, err := egressRelayArgs(bad); err == nil {
			t.Errorf("accepted %v", bad)
		}
	}
}
