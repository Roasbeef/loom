package main

import (
	"reflect"
	"strings"
	"testing"

	"github.com/roasbeef/loom/sandbox/internal/jail"
)

// The stage-2 command line is the helper's own, and the payload's argv
// follows `--` verbatim: a payload argument that happens to be spelled like
// a flag must reach the payload, never the parser.
func TestParseStage2ArgsKeepsPayloadArgvVerbatim(t *testing.T) {
	cfg, err := parseStage2Args([]string{"--cwd", "/work", "--", "sh", "-c", "--cwd"})
	if err != nil {
		t.Fatalf("parse: %v", err)
	}
	want := jail.Stage2Config{Cwd: "/work", Argv: []string{"sh", "-c", "--cwd"}}
	if !reflect.DeepEqual(cfg, want) {
		t.Fatalf("config = %#v, want %#v", cfg, want)
	}
}

// The proxy flags carry the helper's relay config and port, and a relay
// flag without both of its values is a usage error rather than a relay
// started with half a destination.
func TestParseStage2ArgsReadsTheProxyFlags(t *testing.T) {
	cfg, err := parseStage2Args([]string{
		"--cwd", "/", jail.ScratchMountedFlag,
		jail.EgressRelayFlag,
		jail.EgressRelayListen, "127.0.0.1:40000",
		jail.EgressRelayConnect, "/loom-egress-proxy/proxy.sock",
		"--", "true",
	})
	if err != nil {
		t.Fatalf("parse: %v", err)
	}
	relay := cfg.EgressRelay
	if relay == nil || relay.Listen != "127.0.0.1:40000" ||
		relay.Connect != "/loom-egress-proxy/proxy.sock" {
		t.Fatalf("relay config = %#v", relay)
	}
	if !cfg.ScratchMounted || cfg.EgressPort != "" || cfg.Cwd != "/" {
		t.Fatalf("config = %#v", cfg)
	}

	cfg, err = parseStage2Args([]string{
		jail.EgressAppliedFlag, "51234", "--cwd", "/w", "--", "true"})
	if err != nil || cfg.EgressPort != "51234" || cfg.Cwd != "/w" {
		t.Fatalf("applied flag: cfg %#v, err %v", cfg, err)
	}

	for _, bad := range [][]string{
		{jail.EgressRelayFlag},
		{jail.EgressRelayFlag, jail.EgressRelayListen, "127.0.0.1:1"},
		{jail.EgressRelayFlag, "--connect", "/x"},
		// The connect flag misspelled, and the listen value missing.
		{jail.EgressRelayFlag, jail.EgressRelayListen, "--connect", "/x"},
		{jail.EgressRelayFlag, jail.EgressRelayListen, "a"},
		{jail.EgressAppliedFlag},
		{"--cwd"},
		{"--unknown"},
	} {
		if _, err := parseStage2Args(bad); err == nil {
			t.Errorf("accepted %v", bad)
		} else if !strings.Contains(err.Error(), "requires") &&
			!strings.Contains(err.Error(), "unknown") {
			t.Errorf("error for %v does not say what is missing: %v", bad, err)
		}
	}
}
