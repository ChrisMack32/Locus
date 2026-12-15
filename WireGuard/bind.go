package main

import (
	"errors"
	"net"
	"net/netip"
	"sync"

	"golang.zx2c4.com/wireguard/conn"
)

var localhost = netip.MustParseAddr("127.0.0.1")

// WireGuard's default bind would expose a wildcard UDP socket. Locus has only
// one peer, another application on this phone, so keep both directions on lo0.
type localBind struct {
	mu     sync.Mutex
	socket *net.UDPConn
}

func (b *localBind) Open(port uint16) ([]conn.ReceiveFunc, uint16, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.socket != nil {
		return nil, 0, conn.ErrBindAlreadyOpen
	}
	local := netip.AddrPortFrom(localhost, port)
	s, err := net.ListenUDP("udp4", net.UDPAddrFromAddrPort(local))
	if err != nil {
		return nil, 0, err
	}
	b.socket = s
	receive := func(packets [][]byte, sizes []int, endpoints []conn.Endpoint) (int, error) {
		for {
			n, from, err := s.ReadFromUDPAddrPort(packets[0])
			if err != nil {
				return 0, err
			}
			if from.Addr() == localhost {
				sizes[0] = n
				endpoints[0] = &conn.StdNetEndpoint{AddrPort: from}
				return 1, nil
			}
		}
	}
	return []conn.ReceiveFunc{receive}, s.LocalAddr().(*net.UDPAddr).AddrPort().Port(), nil
}

func (b *localBind) Close() error {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.socket == nil {
		return nil
	}
	err := b.socket.Close()
	b.socket = nil
	return err
}

func (b *localBind) Send(packets [][]byte, ep conn.Endpoint) error {
	addr, ok := ep.(*conn.StdNetEndpoint)
	if !ok || addr.Addr() != localhost {
		return conn.ErrWrongEndpointType
	}
	b.mu.Lock()
	s := b.socket
	b.mu.Unlock()
	if s == nil {
		return net.ErrClosed
	}
	for _, p := range packets {
		if _, err := s.WriteToUDPAddrPort(p, addr.AddrPort); err != nil {
			return err
		}
	}
	return nil
}

func (*localBind) ParseEndpoint(value string) (conn.Endpoint, error) {
	target, err := netip.ParseAddrPort(value)
	if err != nil || target.Addr() != localhost || target.Port() == 0 {
		return nil, errors.New("not a local IPv4 endpoint")
	}
	return &conn.StdNetEndpoint{AddrPort: target}, nil
}

func (*localBind) SetMark(uint32) error { return nil }
func (*localBind) BatchSize() int       { return 1 }
