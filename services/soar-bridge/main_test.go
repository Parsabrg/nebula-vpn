package main

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"io"
	"net"
	"testing"
	"time"

	"github.com/getlantern/soar"
)

func TestNormalizeResolver(t *testing.T) {
	for in, want := range map[string]string{
		"1.2.3.4":       "1.2.3.4:53",
		"1.2.3.4:5353":  "1.2.3.4:5353",
		"[::1]:53":      "[::1]:53",
		"2001:db8::1":   "[2001:db8::1]:53",
		"example.org":   "",
		"bad:host:x:53": "",
	} {
		if got := normalizeResolver(in); got != want {
			t.Errorf("normalizeResolver(%q) = %q, want %q", in, got, want)
		}
	}
}

// The server reaches only its fixed target, whatever the client names, and
// bytes go both ways through the tunnel.
func TestFixedTarget(t *testing.T) {
	echo, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer echo.Close()
	go func() {
		for {
			c, err := echo.Accept()
			if err != nil {
				return
			}
			go func() { io.Copy(c, c); c.Close() }()
		}
	}()

	pub, priv, _ := ed25519.GenerateKey(rand.Reader)
	pc, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go soar.Serve(ctx, pc, soar.ServerConfig{
		Zone:       "t.example.org",
		PrivateKey: priv,
		Dial:       fixedDial(echo.Addr().String()),
	})

	c, err := soar.NewClient(soar.Config{
		Zone:      "t.example.org",
		ServerKey: pub,
		Resolvers: []string{pc.LocalAddr().String()},
		TCP:       "off",
	})
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	dialCtx, done := context.WithTimeout(ctx, 20*time.Second)
	defer done()
	conn, err := c.DialContext(dialCtx, "tcp", "elsewhere.example:443")
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(20 * time.Second))
	if _, err := conn.Write([]byte("ping")); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 4)
	if _, err := io.ReadFull(conn, buf); err != nil || string(buf) != "ping" {
		t.Fatalf("echo = %q, %v", buf, err)
	}
}
