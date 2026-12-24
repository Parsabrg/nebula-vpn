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

// talk runs dialSocks against a client that sends in, and returns the address
// dialled ("" for none) and everything the client was answered.
func talk(t *testing.T, in []byte) (string, []byte) {
	t.Helper()
	client, server := net.Pipe()
	dialled := ""
	go func() {
		remote, err := dialSocks(context.Background(), server, socksAccount{"u", "pw"},
			func(_ context.Context, _, address string) (net.Conn, error) {
				dialled = address
				a, b := net.Pipe()
				b.Close()
				return a, nil
			})
		if err == nil {
			remote.Close()
		}
		server.Close()
	}()
	go client.Write(in)
	out, _ := io.ReadAll(client)
	return dialled, out
}

func TestSocks(t *testing.T) {
	login := []byte{5, 1, 2, 1, 1, 'u', 2, 'p', 'w'}
	with := func(rest ...byte) []byte { return append(append([]byte{}, login...), rest...) }
	name := append(append(with(5, 1, 0, 3, 11), "example.org"...), 1, 187)
	for label, c := range map[string]struct {
		in   []byte
		want string
		last byte
	}{
		"a name":         {name, "example.org:443", socksOK},
		"an address":     {with(5, 1, 0, 1, 192, 0, 2, 7, 0, 80), "192.0.2.7:80", socksOK},
		"UDP is refused": {with(5, 3, 0, 1, 0, 0, 0, 0, 0, 0), "", socksUnsupported},
		"wrong password": {[]byte{5, 1, 2, 1, 1, 'u', 2, 'n', 'o'}, "", 1},
		"no password":    {[]byte{5, 1, 0}, "", 0xff},
	} {
		got, out := talk(t, c.in)
		if got != c.want {
			t.Errorf("%s: dialled %q, want %q", label, got, c.want)
		}
		code := byte(0)
		if len(out) >= 14 {
			code = out[5]
		} else if len(out) > 0 {
			code = out[len(out)-1]
		}
		if code != c.last {
			t.Errorf("%s: answered %v, want code %d", label, out, c.last)
		}
	}
}

// A server that dials what it is asked to, as other people's do, reached with
// SOCKS5 through a real tunnel.
func TestSocksThroughTunnel(t *testing.T) {
	site, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer site.Close()
	go func() {
		c, err := site.Accept()
		if err == nil {
			io.Copy(c, c)
			c.Close()
		}
	}()
	pub, priv, _ := ed25519.GenerateKey(rand.Reader)
	pc, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	go soar.Serve(ctx, pc, soar.ServerConfig{
		Zone: "t.example.org", PrivateKey: priv, Dial: (&net.Dialer{}).DialContext,
	})
	tunnel, err := soar.NewClient(soar.Config{
		Zone: "t.example.org", ServerKey: pub, Resolvers: []string{pc.LocalAddr().String()}, TCP: "off",
	})
	if err != nil {
		t.Fatal(err)
	}
	defer tunnel.Close()

	app, local := net.Pipe()
	defer app.Close()
	go forward(ctx, tunnel, local, &socksAccount{"u", "pw"}, logger(false))
	app.SetDeadline(time.Now().Add(25 * time.Second))
	port := site.Addr().(*net.TCPAddr).Port
	go app.Write([]byte{5, 1, 2, 1, 1, 'u', 2, 'p', 'w', 5, 1, 0, 1, 127, 0, 0, 1, byte(port >> 8), byte(port), 'p', 'i', 'n', 'g'})
	answer := make([]byte, 2+2+10+4)
	if _, err := io.ReadFull(app, answer); err != nil || string(answer[14:]) != "ping" {
		t.Fatalf("answer = %v, %v", answer, err)
	}
}
