package main

import (
	"bytes"
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"net/netip"
	"testing"
	"time"

	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun/netstack"
)

func keys(t *testing.T) (private, public [32]byte) {
	t.Helper()
	key, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return [32]byte(key.Bytes()), [32]byte(key.PublicKey().Bytes())
}

// Model WireGuard.app with a second real WireGuard device and a userspace IP
// stack. Neither the OS routing table nor a physical VPN interface is touched.
func TestEncryptedRoundTrip(t *testing.T) {
	srv, srvPub := keys(t)
	cli, cliPub := keys(t)
	var p peer
	if p.start(srv, cliPub) != 0 || p.ready() {
		t.Fatal("expected a listening but unauthenticated peer")
	}
	defer p.stop()

	local := netip.MustParseAddr("10.7.0.10")
	remote := netip.MustParseAddrPort("10.7.0.1:42312")
	tun, stack, err := netstack.CreateNetTUN([]netip.Addr{local}, nil, 1280)
	if err != nil {
		t.Fatal(err)
	}
	client := device.NewDevice(tun, &localBind{}, device.NewLogger(device.LogLevelSilent, ""))
	defer client.Close()
	config := fmt.Sprintf("private_key=%x\npublic_key=%x\nallowed_ip=10.7.0.1/32\nendpoint=127.0.0.1:52831\npersistent_keepalive_interval=15\n", cli, srvPub)
	if err := client.IpcSet(config); err != nil {
		t.Fatal(err)
	}
	if err := client.Up(); err != nil {
		t.Fatal(err)
	}
	// The profile initiates, even if the app is not sending any data yet.
	deadline := time.Now().Add(5 * time.Second)
	for !p.ready() && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if !p.ready() || p.start(srv, cliPub) != 0 || !p.ready() {
		t.Fatal("missing authentication or restarting broke the active peer")
	}

	listen := netip.AddrPortFrom(local, remote.Port())
	listener, err := stack.ListenTCPAddrPort(listen)
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	c, err := stack.DialContextTCPAddrPort(ctx, remote)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	s, err := listener.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	c.SetDeadline(time.Now().Add(5 * time.Second))
	s.SetDeadline(time.Now().Add(5 * time.Second))
	transfer(t, c, s, bytes.Repeat([]byte("locus"), 1024))
	transfer(t, s, c, []byte("tcp reply"))

	u, err := stack.ListenUDPAddrPort(listen)
	if err != nil {
		t.Fatal(err)
	}
	defer u.Close()
	v, err := stack.DialUDPAddrPort(netip.AddrPort{}, remote)
	if err != nil {
		t.Fatal(err)
	}
	defer v.Close()
	v.SetDeadline(time.Now().Add(5 * time.Second))
	u.SetDeadline(time.Now().Add(5 * time.Second))
	transfer(t, v, u, bytes.Repeat([]byte("udp"), 400))
}

func transfer(t *testing.T, from io.Writer, to io.Reader, payload []byte) {
	t.Helper()
	if _, err := from.Write(payload); err != nil {
		t.Fatal(err)
	}
	got := make([]byte, len(payload))
	if _, err := io.ReadFull(to, got); err != nil || !bytes.Equal(got, payload) {
		t.Fatalf("payload failed to round-trip: %v", err)
	}
}

func TestLocalOnly(t *testing.T) {
	b := &localBind{}
	if _, err := b.ParseEndpoint("192.0.2.10:1234"); err == nil {
		t.Fatal("accepted non-local endpoint")
	}
	if _, _, err := b.Open(0); err != nil {
		t.Fatal(err)
	}
	defer b.Close()
	if s := b.socket.LocalAddr().(*net.UDPAddr); !s.IP.Equal(net.IPv4(127, 0, 0, 1)) {
		t.Fatalf("wrong listener address: %v", s)
	}
	ep := &conn.StdNetEndpoint{AddrPort: netip.MustParseAddrPort("192.0.2.10:1234")}
	if err := b.Send(nil, ep); err == nil {
		t.Fatal("outbound endpoint not checked")
	}
}

func TestLifecycle(t *testing.T) {
	priv, pub := keys(t)
	_, client := keys(t)
	var p peer
	defer p.stop()
	if p.start(priv, [32]byte{}) != 1 || p.start([32]byte{}, client) != 1 || p.start(priv, pub) != 1 {
		t.Fatal("missing keys or self pairing accepted")
	}
	listener, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: listenPort})
	if err != nil {
		t.Fatal(err)
	}
	rc := p.start(priv, client)
	listener.Close()
	if rc != 2 || p.ready() {
		t.Fatal("occupied UDP port must be a visible failure")
	}
	if p.start(priv, client) != 0 {
		t.Fatal("failed to recover after a port conflict")
	}
	p.stop()
	p.stop()
	if p.ready() || p.start(priv, client) != 0 {
		t.Fatal("restart failed")
	}
}

func TestPacketBoundary(t *testing.T) {
	packet := make([]byte, 28)
	packet[0], packet[9] = 0x45, 17
	binary.BigEndian.PutUint16(packet[2:], uint16(len(packet)))
	copy(packet[12:16], clientIP[:])
	copy(packet[16:20], deviceIP[:])
	if reflected(packet) == nil {
		t.Fatal("rejected local datagram")
	}
	for _, field := range []int{0, 3, 9, 12, 16} {
		changed := bytes.Clone(packet)
		changed[field] ^= 42
		if reflected(changed) != nil {
			t.Fatalf("accepted invalid field at offset %d", field)
		}
	}
	if reflected(packet[:19]) != nil || reflected(make([]byte, mtu+1)) != nil {
		t.Fatal("accepted invalid lengths")
	}
}
