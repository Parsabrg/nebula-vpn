package main

import (
	"context"
	"crypto/subtle"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"strconv"
	"time"
)

// socksAccount is what a SOCKS5 client has to send. Never empty: loopback is
// open to every program on the device.
type socksAccount struct{ user, pass string }

const (
	socksVersion = 5
	socksOK      = 0
	socksFailed  = 1
	// Also the answer to UDP ASSOCIATE: the tunnel carries streams only.
	socksUnsupported = 7
	socksBadAddress  = 8
)

// socksRequest reads one SOCKS5 greeting, login and CONNECT from c and returns
// the address asked for. The caller answers with socksReply once it dialled.
func socksRequest(c net.Conn, account socksAccount) (string, error) {
	c.SetDeadline(time.Now().Add(10 * time.Second))
	defer c.SetDeadline(time.Time{})
	head := make([]byte, 2)
	if _, err := io.ReadFull(c, head); err != nil {
		return "", err
	}
	methods := make([]byte, head[1])
	if _, err := io.ReadFull(c, methods); err != nil {
		return "", err
	}
	login := false
	for _, m := range methods {
		login = login || m == 2
	}
	if head[0] != socksVersion || !login {
		c.Write([]byte{socksVersion, 0xff})
		return "", errors.New("not a SOCKS5 client with a password")
	}
	c.Write([]byte{socksVersion, 2})

	version := make([]byte, 1)
	if _, err := io.ReadFull(c, version); err != nil {
		return "", err
	}
	user, err := socksString(c)
	if err != nil {
		return "", err
	}
	pass, err := socksString(c)
	if err != nil {
		return "", err
	}
	right := subtle.ConstantTimeCompare(user, []byte(account.user)) &
		subtle.ConstantTimeCompare(pass, []byte(account.pass))
	if right != 1 {
		c.Write([]byte{1, 1})
		return "", errors.New("wrong account")
	}
	c.Write([]byte{1, 0})

	request := make([]byte, 4)
	if _, err := io.ReadFull(c, request); err != nil {
		return "", err
	}
	var host string
	switch request[3] {
	case 1, 4:
		ip := make([]byte, map[byte]int{1: 4, 4: 16}[request[3]])
		if _, err := io.ReadFull(c, ip); err != nil {
			return "", err
		}
		host = net.IP(ip).String()
	case 3:
		name, err := socksString(c)
		if err != nil {
			return "", err
		}
		host = string(name)
	default:
		socksReply(c, socksBadAddress)
		return "", errors.New("unknown address type")
	}
	port := make([]byte, 2)
	if _, err := io.ReadFull(c, port); err != nil {
		return "", err
	}
	if request[1] != 1 {
		socksReply(c, socksUnsupported)
		return "", errors.New("only CONNECT is carried")
	}
	return net.JoinHostPort(host, strconv.Itoa(int(binary.BigEndian.Uint16(port)))), nil
}

func socksString(c net.Conn) ([]byte, error) {
	size := make([]byte, 1)
	if _, err := io.ReadFull(c, size); err != nil {
		return nil, err
	}
	value := make([]byte, size[0])
	_, err := io.ReadFull(c, value)
	return value, err
}

func socksReply(c net.Conn, code byte) {
	c.Write([]byte{socksVersion, code, 0, 1, 0, 0, 0, 0, 0, 0})
}

// dialSocks answers one SOCKS5 client with a stream dialled by dial.
func dialSocks(ctx context.Context, c net.Conn, account socksAccount,
	dial func(context.Context, string, string) (net.Conn, error)) (net.Conn, error) {
	target, err := socksRequest(c, account)
	if err != nil {
		return nil, err
	}
	remote, err := dial(ctx, "tcp", target)
	if err != nil {
		socksReply(c, socksFailed)
		return nil, err
	}
	socksReply(c, socksOK)
	return remote, nil
}
