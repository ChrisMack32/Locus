# Locus WireGuard loopback

[User setup](../SETUP.md#3-connect-a-tunnel-helper) · [Third-party notices](../Locus/Resources/WireGuardLicenses.txt)

The [Geovo 0.12.0 description](https://geovo.app/wireguard-helper) explains why
a stock WireGuard profile alone isn't a replacement for LocalDevVPN. This is
an independent implementation with its own peer and keys.

- WireGuard.app owns the iOS tunnel interface (`10.7.0.10/32`). The generated
  profile includes only the device destination (`10.7.0.1/32`); no default
  route, DNS server or remote endpoint. Keepalive initiates the handshake.
- Locus starts [wireguard-go](https://git.zx2c4.com/wireguard-go/) in-process
  with a UDP socket bound to `127.0.0.1:52831`. It accepts just its paired
  client key and source address. It does not create a system TUN or expose IPC.
- The in-memory TUN returns only IPv4 TCP/UDP traffic between these two addresses.
  Exchanging the source and destination IPs leaves the IP and transport
  checksums unchanged. Ports and payloads are not rewritten. The return path
  goes through authenticated WireGuard encryption, not a TCP forwarder.
- Swift owns the per-installation key material in the Keychain. The status
  combines the expected VPN route with a handshake in the last 180 seconds.
  It is not a live reachability guarantee or a pairing check. Foregrounding
  resumes the peer; changing helpers or forgetting keys stops it.

## Build

Use Go 1.26 or newer and the iPhoneOS SDK. Xcode runs `build.sh` before linking
the app. The phase uses Go's normal module and build caches, so the Locus target
disables Xcode user script sandboxing. There is no download of prebuilt
WireGuard libraries. Versions and checksums are tracked in `go.mod` and
`go.sum`; the build runs with `-mod=readonly`, workspace and toolchain
auto-selection disabled. To prefetch dependencies, run `go mod download` from
this directory. No system VPN entitlement is added to Locus.

## Verification

On a Mac or Linux machine with Go and a C compiler, from this directory:

```sh
go mod verify
go vet ./...
go test -race -timeout 60s ./...
```

The integration test creates a second WireGuard device on localhost with its
own in-memory TCP/IP stack. It checks profile-initiated authentication and
application payload exchange over TCP and UDP. It needs UDP port 52831 free,
but no privileges, VPN, Apple credentials or physical device. gVisor is only
used by the tests, not linked into the app.

Before release, verify on a physical iPhone:

1. Build for an arm64 iOS device. Pair normally. With no LocalDevVPN, export
   and import the profile, verify iOS asks for permission, then check that the
   selected profile reports an authenticated peer and Apple pairing works.
2. Disable the profile or select an unrelated VPN. Verify the WireGuard
   status no longer claims an authenticated route.
3. Relaunch, background/resume and switch network; check recovery, including
   an off/on toggle if WireGuard is still using a stale session.
4. Forget keys. Confirm the old profile cannot authenticate. Re-export and
   re-import a new profile and repeat the connection check.
5. On a phone with LocalDevVPN already installed, verify the previous helper,
   custom IP and pairing remain usable after switching back.
