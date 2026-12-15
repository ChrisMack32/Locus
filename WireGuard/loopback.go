package main

import (
	"encoding/binary"
	"os"

	"golang.zx2c4.com/wireguard/tun"
)

const mtu = 1280

var clientIP = [4]byte{10, 7, 0, 10}
var deviceIP = [4]byte{10, 7, 0, 1}

// This is wireguard-go's in-memory TUN, not an iOS Network Extension. The
// WireGuard app owns the actual interface on the phone. Return each authenticated
// TCP/UDP packet to that interface with reversed addresses (not reversed ports).
// IPv4 and TCP/UDP pseudo-header sums are invariant under this permutation.
func reflected(p []byte) []byte {
	if len(p) < 20 || len(p) > mtu || p[0] != 0x45 ||
		int(binary.BigEndian.Uint16(p[2:])) != len(p) ||
		(p[9] != 6 && p[9] != 17) ||
		[4]byte(p[12:16]) != clientIP || [4]byte(p[16:20]) != deviceIP {
		return nil
	}
	out := make([]byte, len(p))
	copy(out, p)
	copy(out[12:16], deviceIP[:])
	copy(out[16:20], clientIP[:])
	return out
}

type loopback struct {
	packets chan []byte
	events  chan tun.Event
	done    chan struct{}
}

func newLoopback() *loopback {
	return &loopback{make(chan []byte, 128), make(chan tun.Event), make(chan struct{})}
}

func (t *loopback) Read(bufs [][]byte, sizes []int, offset int) (int, error) {
	select {
	case <-t.done:
		return 0, os.ErrClosed
	case p := <-t.packets:
		sizes[0] = copy(bufs[0][offset:], p)
		return 1, nil
	}
}

func (t *loopback) Write(bufs [][]byte, offset int) (int, error) {
	for i, buf := range bufs {
		if p := reflected(buf[offset:]); p != nil {
			select {
			case <-t.done:
				return i, os.ErrClosed
			case t.packets <- p:
			default: // Never stall WireGuard's receive worker on a full queue.
			}
		}
	}
	return len(bufs), nil
}

func (t *loopback) Close() error {
	close(t.done)
	close(t.events)
	return nil
}

func (t *loopback) Events() <-chan tun.Event { return t.events }
func (*loopback) File() *os.File             { return nil }
func (*loopback) MTU() (int, error)          { return mtu, nil }
func (*loopback) BatchSize() int             { return 1 }
func (*loopback) Name() (string, error)      { return "Locus", nil }
