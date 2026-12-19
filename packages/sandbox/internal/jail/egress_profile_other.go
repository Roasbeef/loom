//go:build !darwin

// The macOS profile function on every other platform.
//
// seatbelt.go is pure profile rendering and compiles everywhere, so a test
// on Linux can still render a profile for a policy; the proxy network
// section of that profile is macOS-only and has no meaning elsewhere. The
// stub keeps the package compiling and says in the profile that nothing was
// granted, which is the fail-closed shape: narrower than proxy mode asked
// for, never wider.

package jail

// seatbeltProxyNetworkProfile grants nothing where there is no Seatbelt. A
// profile rendered off macOS is never applied to a process, and one that
// says so is a jail with no route, never one with a route nobody chose.
func seatbeltProxyNetworkProfile(port string) string {
	return "; network mode proxy is enforced by macOS Seatbelt only\n"
}
