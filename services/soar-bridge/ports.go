package main

import (
	"context"
	"net"
	"time"
)

const (
	// How long a port waits for its answer. Soar still learns a slow resolver's
	// delay from an answer this late.
	portWait = 10 * time.Second
	// How long it stays open after one, for the real answer behind a forged one.
	portLinger = time.Second
)

// freshPorts is a net.PacketConn that sends each query from its own UDP port,
// as ordinary resolvers do (RFC 5452). Soar keeps one socket for the whole
// session, and some networks let only a handful of answers through to one port
// before they drop the rest, whichever resolver they come from.
type freshPorts struct {
	in     chan answer
	closed context.Context
	close  context.CancelFunc
}

type answer struct {
	data []byte
	from net.Addr
}

func listenFreshPorts(context.Context, string, string) (net.PacketConn, error) {
	ctx, cancel := context.WithCancel(context.Background())
	return &freshPorts{in: make(chan answer, 256), closed: ctx, close: cancel}, nil
}

func (f *freshPorts) WriteTo(query []byte, to net.Addr) (int, error) {
	if f.closed.Err() != nil {
		return 0, net.ErrClosed
	}
	pc, err := net.ListenPacket("udp", ":0")
	if err != nil {
		return 0, err
	}
	n, err := pc.WriteTo(query, to)
	if err != nil {
		pc.Close()
		return n, err
	}
	go f.receive(pc)
	return n, nil
}

func (f *freshPorts) receive(pc net.PacketConn) {
	stop := context.AfterFunc(f.closed, func() { pc.Close() })
	defer pc.Close()
	defer stop()
	pc.SetReadDeadline(time.Now().Add(portWait))
	for first := true; ; first = false {
		buf := make([]byte, 4096) // answers are at most 1232 bytes
		n, from, err := pc.ReadFrom(buf)
		if err != nil {
			return
		}
		if first {
			pc.SetReadDeadline(time.Now().Add(portLinger))
		}
		select {
		case f.in <- answer{buf[:n], from}:
		case <-f.closed.Done():
			return
		}
	}
}

func (f *freshPorts) ReadFrom(b []byte) (int, net.Addr, error) {
	select {
	case a := <-f.in:
		return copy(b, a.data), a.from, nil
	case <-f.closed.Done():
		return 0, nil, net.ErrClosed
	}
}

func (f *freshPorts) Close() error {
	f.close()
	return nil
}

// Soar uses none of these on its UDP socket.
func (f *freshPorts) LocalAddr() net.Addr              { return &net.UDPAddr{} }
func (f *freshPorts) SetDeadline(time.Time) error      { return nil }
func (f *freshPorts) SetReadDeadline(time.Time) error  { return nil }
func (f *freshPorts) SetWriteDeadline(time.Time) error { return nil }
