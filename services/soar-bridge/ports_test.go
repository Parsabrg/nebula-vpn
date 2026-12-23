package main

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"io"
	"net"
	"sync"
	"testing"
	"time"

	"github.com/getlantern/soar"
)

// perPortLimit relays DNS to server but gives each client port only `limit`
// answers, like the networks freshPorts is for. It returns its address.
func perPortLimit(t *testing.T, server net.Addr, limit int) string {
	t.Helper()
	front, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { front.Close() })
	go func() {
		var mu sync.Mutex
		ports := map[string]net.PacketConn{}
		t.Cleanup(func() {
			mu.Lock()
			defer mu.Unlock()
			for _, p := range ports {
				p.Close()
			}
		})
		buf := make([]byte, 4096)
		for {
			n, from, err := front.ReadFrom(buf)
			if err != nil {
				return
			}
			mu.Lock()
			back := ports[from.String()]
			if back == nil {
				if back, err = net.ListenPacket("udp", "127.0.0.1:0"); err != nil {
					mu.Unlock()
					continue
				}
				ports[from.String()] = back
				go func() {
					b := make([]byte, 4096)
					for i := 0; ; i++ {
						n, _, err := back.ReadFrom(b)
						if err != nil {
							return
						}
						if i < limit {
							front.WriteTo(b[:n], from)
						}
					}
				}()
			}
			mu.Unlock()
			back.WriteTo(buf[:n], server)
		}
	}()
	return front.LocalAddr().String()
}

// download fetches size bytes through a tunnel whose client opens its UDP
// socket with listen, and returns how many arrived in time.
func download(t *testing.T, size, limit int, wait time.Duration, listen func(context.Context, string, string) (net.PacketConn, error)) int64 {
	t.Helper()
	source, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer source.Close()
	go func() {
		for {
			c, err := source.Accept()
			if err != nil {
				return
			}
			// Closing with the client's byte unread would reset the connection.
			io.ReadFull(c, make([]byte, 1))
			c.Write(make([]byte, size))
			c.Close()
		}
	}()
	pub, priv, _ := ed25519.GenerateKey(rand.Reader)
	pc, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), wait)
	defer cancel()
	go soar.Serve(ctx, pc, soar.ServerConfig{
		Zone: "t.example.org", PrivateKey: priv, Dial: fixedDial(source.Addr().String()),
	})
	c, err := soar.NewClient(soar.Config{
		Zone: "t.example.org", ServerKey: pub, TCP: "off", ListenPacket: listen,
		Resolvers: []string{perPortLimit(t, pc.LocalAddr(), limit)},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	conn, err := c.DialContext(ctx, "tcp", "target:443")
	if err != nil {
		return 0
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(wait))
	if _, err := conn.Write([]byte("x")); err != nil {
		return 0
	}
	n, _ := io.Copy(io.Discard, conn)
	return n
}

func TestFreshPortsPassAPerPortLimit(t *testing.T) {
	const size = 200_000
	if got := download(t, size, 10, 30*time.Second, listenFreshPorts); got != size {
		t.Errorf("with a port per query: %d of %d bytes", got, size)
	}
	// The same network stops Soar's single socket; without this the test
	// would pass on a relay that limits nothing.
	if got := download(t, size, 10, 4*time.Second, nil); got >= size {
		t.Errorf("one socket got all %d bytes through a limit of 10 answers", got)
	}
}

func TestFreshPortsClose(t *testing.T) {
	pc, _ := listenFreshPorts(context.Background(), "udp", ":0")
	done := make(chan error, 1)
	go func() { _, _, err := pc.ReadFrom(make([]byte, 1)); done <- err }()
	pc.Close()
	select {
	case err := <-done:
		if err == nil {
			t.Error("ReadFrom returned no error after Close")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("ReadFrom still waits after Close")
	}
	if _, err := pc.WriteTo([]byte("x"), &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 9}); err == nil {
		t.Error("WriteTo works after Close")
	}
}
