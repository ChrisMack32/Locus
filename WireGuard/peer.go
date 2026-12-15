package main

import (
	"bytes"
	"crypto/ecdh"
	"crypto/sha256"
	"fmt"
	"strconv"
	"sync"
	"time"

	"golang.zx2c4.com/wireguard/device"
)

const listenPort = 52831

type peer struct {
	mu          sync.Mutex
	dev         *device.Device
	fingerprint [32]byte
	lastBind    time.Time
}

// start accepts per-installation keys from the iOS keychain. There is no
// config file parser, default peer, IPC listener or remote endpoint.
func (p *peer) start(private, public [32]byte) int32 {
	if private == [32]byte{} || public == [32]byte{} {
		return 1
	}
	curve := ecdh.X25519()
	server, err := curve.NewPrivateKey(private[:])
	if err != nil {
		return 1
	}
	client, err := curve.NewPublicKey(public[:])
	if err != nil || client.Equal(server.PublicKey()) {
		return 1
	}
	if _, err := server.ECDH(client); err != nil {
		return 1
	}

	p.mu.Lock()
	defer p.mu.Unlock()
	identity := sha256.Sum256(append(server.PublicKey().Bytes(), public[:]...))
	if p.dev != nil {
		if identity == p.fingerprint {
			// Returning from a long suspension can leave a defunct UDP socket.
			if time.Since(p.lastBind) < device.RejectAfterTime || p.authenticated() {
				return 0
			}
			if p.dev.BindUpdate() == nil {
				p.lastBind = time.Now()
				return 0
			}
		}
		p.closeLocked()
	}

	d := device.NewDevice(newLoopback(), &localBind{}, device.NewLogger(device.LogLevelSilent, ""))
	config := fmt.Sprintf("private_key=%x\nlisten_port=%d\npublic_key=%x\nallowed_ip=%d.%d.%d.%d/32\n",
		private, listenPort, public, clientIP[0], clientIP[1], clientIP[2], clientIP[3])
	if d.IpcSet(config) != nil || d.Up() != nil {
		d.Close()
		return 2
	}
	p.dev, p.fingerprint, p.lastBind = d, identity, time.Now()
	return 0
}

func (p *peer) closeLocked() {
	if p.dev != nil {
		p.dev.Close()
		p.dev = nil
		p.fingerprint = [32]byte{}
	}
}

func (p *peer) stop() {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.closeLocked()
}

func (p *peer) ready() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.dev != nil && p.authenticated()
}

// Extract only the single peer's handshake timestamp; never retain, log,
// export or convert the whole (sensitive) WireGuard status buffer to a string.
type handshakeTime int64

func (h *handshakeTime) Write(data []byte) (int, error) {
	_, tail, found := bytes.Cut(data, []byte("last_handshake_time_sec="))
	if found {
		value, _, _ := bytes.Cut(tail, []byte{'\n'})
		if seconds, err := strconv.ParseInt(string(value), 10, 64); err == nil {
			*h = handshakeTime(seconds)
		}
	}
	return len(data), nil
}

func (p *peer) authenticated() bool {
	var seconds handshakeTime
	if p.dev.IpcGetOperation(&seconds) != nil || seconds <= 0 {
		return false
	}
	elapsed := time.Since(time.Unix(int64(seconds), 0))
	return elapsed >= 0 && elapsed < device.RejectAfterTime
}
