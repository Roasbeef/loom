package jail

import (
	"strings"
	"testing"

	"github.com/roasbeef/loom/sandbox/internal/policy"
)

// The proxy's socket is a helper mount: it rides after every mask and after
// the scratch tmpfs, so the jail can actually see the socket, and the
// mount audit does not count it among the policy's own mounts, which the
// broker checks against the list it sent.
func TestProxySocketMountSurvivesTheMasksAndIsNotAPolicyMount(t *testing.T) {
	pol := basePol()
	pol.Network = policy.Network{Mode: policy.NetworkProxy, Allow: []string{"example.com"}}
	// The entry Start builds on Linux, spelled directly because the
	// sidecar that builds it listens on a real unix socket.
	socketMount := MountOp{
		Class: ClassHelperMount,
		Path:  EgressMountPath,
		Argv:  []string{"--ro-bind", "/helper/egress-dir", EgressMountPath},
	}
	plan := mountPlanWithSystemRoots(pol, nil, "", SystemRoots, socketMount)

	scratch := -1
	socket := -1
	for i, op := range plan {
		switch {
		case op.Class == ClassScratchTmpfs:
			scratch = i
		case op.Class == ClassHelperMount && op.Path == EgressMountPath:
			socket = i
		}
		if op.Class.IsMask() && socket >= 0 && i > socket {
			t.Fatalf("a mask %v follows the proxy socket mount", op)
		}
	}
	if socket < 0 {
		t.Fatalf("the plan lacks the proxy socket mount: %v", plan)
	}
	if scratch >= 0 && socket < scratch {
		t.Fatalf("the proxy socket mount at %d precedes the scratch tmpfs at %d, "+
			"so the tmpfs hides it", socket, scratch)
	}

	// The audit counts only what the policy sent. This policy sends no
	// mount, so both bind counts must be zero even though the plan carries
	// the helper's socket mount: the broker compares these counts with the
	// list it sent, and a mount it never sent must not appear in them.
	report := AuditMounts(pol, plan)
	if !strings.Contains(report.Applied, "bind_ro=0,bind_rw=0") {
		t.Fatalf("the mount audit counted the helper mount as a policy mount: %q",
			report.Applied)
	}

	// And with a policy mount of its own, that one is counted and the
	// socket still is not.
	withMount := pol
	withMount.Mounts = []policy.Mount{{Path: "/work/.cap/s", Access: policy.MountReadOnly}}
	if report := AuditMounts(withMount, mountPlanWithSystemRoots(withMount,
		nil, "", SystemRoots, socketMount)); !strings.Contains(report.Applied,
		"bind_ro=1,bind_rw=0") {
		t.Fatalf("the policy's own mount was not counted alone: %q", report.Applied)
	}
}

// The helper mount class is not a mask and sits in the explicit phase, after
// every mask class in the constant order.
func TestHelperMountClassIsNotAMaskAndSortsLast(t *testing.T) {
	if ClassHelperMount.IsMask() {
		t.Fatal("a helper mount is treated as a mask")
	}
	if ClassHelperMount.phase() != phaseExplicit {
		t.Fatalf("helper mount phase = %d, want the explicit phase %d",
			ClassHelperMount.phase(), phaseExplicit)
	}
	if ClassHelperMount < ClassMountReadOnly {
		t.Fatal("the helper mount sorts before the policy's read-only mounts")
	}
}
