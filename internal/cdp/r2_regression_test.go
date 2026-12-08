package cdp

import (
	"bufio"
	"context"
	"net"
	"testing"
	"time"
)

func TestR2DialWSPropagatesContextDeadlineToHandshake(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	accepted := make(chan net.Conn, 1)
	go func() {
		c, err := ln.Accept()
		if err == nil {
			accepted <- c
		}
	}()
	ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
	defer cancel()
	start := time.Now()
	_, err = DialWS(ctx, "ws://"+ln.Addr().String()+"/ws")
	if err == nil {
		t.Fatal("stalled handshake unexpectedly succeeded")
	}
	if elapsed := time.Since(start); elapsed > 900*time.Millisecond {
		t.Fatalf("handshake ignored context deadline, elapsed=%v err=%v", elapsed, err)
	}
	select {
	case c := <-accepted:
		_ = c.Close()
	case <-time.After(time.Second):
		t.Fatal("server never accepted websocket TCP connection")
	}
}

func TestR2CallTimeoutDeletesPending(t *testing.T) {
	release := make(chan struct{})
	wsurl, stop := startWSServer(t, func(c net.Conn, br *bufio.Reader) {
		_, _, _ = readClientFrame(br)
		<-release
	})
	defer stop()
	defer close(release)
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	ws, err := DialWS(ctx, wsurl)
	if err != nil {
		t.Fatal(err)
	}
	c := NewClient(ws)
	defer c.Close()
	callCtx, callCancel := context.WithTimeout(context.Background(), 80*time.Millisecond)
	defer callCancel()
	_, err = c.Evaluate(callCtx, "1+1")
	if err == nil {
		t.Fatal("unanswered call unexpectedly succeeded")
	}
	c.mu.Lock()
	pending := len(c.pending)
	c.mu.Unlock()
	if pending != 0 {
		t.Fatalf("timed-out call left %d pending entries", pending)
	}
}
