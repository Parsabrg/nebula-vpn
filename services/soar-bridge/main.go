// Command nebula-soar runs Soar (github.com/getlantern/soar), a DNS tunnel,
// as one of Nebula's DNS tunnel engines.
//
// Upstream's own server dials whatever address a client names, so anyone
// with the server's public key could use it as a proxy. Here the server dials
// one fixed target (the server's VLESS Encryption inbound) whatever the
// client asks for: the tunnel key alone reaches nothing, the person's Nebula
// credential is still needed. The client forwards every connection to a
// loopback port through the tunnel, like the other engines' TCP mode.
//
// With -socks the client is a SOCKS5 proxy instead, for a server that is not
// Nebula's and dials what it is asked to. Its account comes from the
// environment (NEBULA_SOCKS, user:password): a command line can be read by
// every program on a desktop.
//
//	nebula-soar keygen
//	nebula-soar pubkey KEYFILE
//	nebula-soar server -zone t.example.org -key-file KEY -listen 127.0.0.1:5312 -target 127.0.0.1:8453
//	nebula-soar client -zone t.example.org -pubkey B64 -resolvers FILE -listen 127.0.0.1:PORT
package main

import (
	"bufio"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"net"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/getlantern/soar"
)

func main() {
	if len(os.Args) < 2 {
		usage()
	}
	switch os.Args[1] {
	case "keygen":
		pub, priv, err := ed25519.GenerateKey(rand.Reader)
		check(err)
		fmt.Println("private", base64.StdEncoding.EncodeToString(priv.Seed()))
		fmt.Println("public ", base64.StdEncoding.EncodeToString(pub))
	case "pubkey":
		if len(os.Args) != 3 {
			usage()
		}
		priv := readKey(os.Args[2])
		fmt.Println(base64.StdEncoding.EncodeToString(priv.Public().(ed25519.PublicKey)))
	case "server":
		server(os.Args[2:])
	case "client":
		client(os.Args[2:])
	case "version":
		fmt.Println(version())
	default:
		usage()
	}
}

func server(args []string) {
	fs := flag.NewFlagSet("server", flag.ExitOnError)
	zone := fs.String("zone", "", "the zone delegated to this server")
	keyFile := fs.String("key-file", "", "file holding the base64 private key seed")
	listen := fs.String("listen", "127.0.0.1:5312", "UDP address to answer DNS on")
	target := fs.String("target", "127.0.0.1:8453", "the only address streams reach")
	verbose := fs.Bool("v", false, "debug logging")
	check(fs.Parse(args))
	if *zone == "" || *keyFile == "" {
		fs.Usage()
		os.Exit(2)
	}
	priv := readKey(*keyFile)
	pc, err := net.ListenPacket("udp", *listen)
	check(err)
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	err = soar.Serve(ctx, pc, soar.ServerConfig{
		Zone:       *zone,
		PrivateKey: priv,
		Dial:       fixedDial(*target),
		Logger:     logger(*verbose),
	})
	if err != nil && ctx.Err() == nil {
		check(err)
	}
}

// fixedDial reaches target whatever address the client names.
func fixedDial(target string) func(context.Context, string, string) (net.Conn, error) {
	var dialer net.Dialer
	return func(ctx context.Context, _, _ string) (net.Conn, error) {
		return dialer.DialContext(ctx, "tcp", target)
	}
}

func client(args []string) {
	fs := flag.NewFlagSet("client", flag.ExitOnError)
	zone := fs.String("zone", "", "the tunnel's zone")
	pubkey := fs.String("pubkey", "", "the server's base64 public key")
	resolvers := fs.String("resolvers", "", "file with one resolver per line (ip or ip:port)")
	listen := fs.String("listen", "127.0.0.1:0", "loopback address to accept connections on")
	tcpMode := fs.String("tcp", "auto", "TCP/53 paths: auto, on, only or off")
	socks := fs.Bool("socks", false, "be a SOCKS5 proxy, account in NEBULA_SOCKS (user:password)")
	verbose := fs.Bool("v", false, "debug logging")
	check(fs.Parse(args))
	var account *socksAccount
	if *socks {
		user, pass, _ := strings.Cut(os.Getenv("NEBULA_SOCKS"), ":")
		if user == "" || pass == "" {
			fmt.Fprintln(os.Stderr, "nebula-soar: -socks needs NEBULA_SOCKS=user:password")
			os.Exit(2)
		}
		account = &socksAccount{user, pass}
	}
	key, err := base64.StdEncoding.DecodeString(strings.TrimSpace(*pubkey))
	if *zone == "" || err != nil || len(key) != ed25519.PublicKeySize {
		fmt.Fprintln(os.Stderr, "nebula-soar: -zone and a base64 32-byte -pubkey are needed")
		os.Exit(2)
	}
	list := readResolvers(*resolvers)
	if len(list) == 0 {
		fmt.Fprintln(os.Stderr, "nebula-soar: no resolvers")
		os.Exit(2)
	}
	log := logger(*verbose)
	c, err := soar.NewClient(soar.Config{
		Zone:         *zone,
		ServerKey:    ed25519.PublicKey(key),
		Resolvers:    list,
		TCP:          *tcpMode,
		ListenPacket: listenFreshPorts,
		Logger:       log,
	})
	check(err)
	defer c.Close()
	ln, err := net.Listen("tcp", *listen)
	check(err)
	// The app reads this line to learn the port when it asked for :0.
	fmt.Printf("listening on %s with %d resolvers\n", ln.Addr(), len(list))
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	go func() { <-ctx.Done(); ln.Close() }()
	for {
		local, err := ln.Accept()
		if err != nil {
			return
		}
		go forward(ctx, c, local, account, log)
	}
}

func forward(ctx context.Context, c *soar.Client, local net.Conn, account *socksAccount, log *slog.Logger) {
	defer local.Close()
	dialCtx, cancel := context.WithTimeout(ctx, 60*time.Second)
	var remote net.Conn
	var err error
	if account != nil {
		remote, err = dialSocks(dialCtx, local, *account, c.DialContext)
	} else {
		// The server ignores the address and dials its fixed target.
		remote, err = c.DialContext(dialCtx, "tcp", "target:443")
	}
	cancel()
	if err != nil {
		log.Warn("dial through the tunnel failed", "err", err)
		return
	}
	defer remote.Close()
	done := make(chan struct{}, 2)
	go func() { io.Copy(remote, local); closeWrite(remote); done <- struct{}{} }()
	go func() { io.Copy(local, remote); closeWrite(local); done <- struct{}{} }()
	<-done
	<-done
}

func closeWrite(c net.Conn) {
	if cw, ok := c.(interface{ CloseWrite() error }); ok {
		cw.CloseWrite()
	}
}

// readResolvers takes `ip`, `ip:port` or `[ipv6]:port`, one per line or
// comma-separated; `#` starts a comment. Port 53 when none is given.
func readResolvers(path string) []string {
	if path == "" {
		return nil
	}
	f, err := os.Open(path)
	check(err)
	defer f.Close()
	var out []string
	seen := map[string]bool{}
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line, _, _ := strings.Cut(sc.Text(), "#")
		for _, entry := range strings.FieldsFunc(line, func(r rune) bool { return r == ',' || r == ' ' || r == '\t' }) {
			if r := normalizeResolver(entry); r != "" && !seen[r] {
				seen[r] = true
				out = append(out, r)
			}
		}
	}
	return out
}

func normalizeResolver(entry string) string {
	if host, port, err := net.SplitHostPort(entry); err == nil {
		if net.ParseIP(host) == nil {
			return ""
		}
		return net.JoinHostPort(host, port)
	}
	if net.ParseIP(entry) == nil {
		return ""
	}
	return net.JoinHostPort(entry, "53")
}

func readKey(path string) ed25519.PrivateKey {
	raw, err := os.ReadFile(path)
	check(err)
	seed, err := base64.StdEncoding.DecodeString(strings.TrimSpace(string(raw)))
	if err != nil || len(seed) != ed25519.SeedSize {
		check(fmt.Errorf("key file must hold a base64 %d-byte seed", ed25519.SeedSize))
	}
	return ed25519.NewKeyFromSeed(seed)
}

func logger(verbose bool) *slog.Logger {
	level := slog.LevelInfo
	if verbose {
		level = slog.LevelDebug
	}
	return slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{Level: level}))
}

func check(err error) {
	if err != nil {
		fmt.Fprintln(os.Stderr, "nebula-soar:", err)
		os.Exit(1)
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, "usage: nebula-soar keygen | pubkey KEYFILE | server ... | client ... | version")
	os.Exit(2)
}
