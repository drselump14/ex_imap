// Command memserver runs go-imap's in-memory IMAP server for ex_imap's
// integration tests.
//
// It listens on three random 127.0.0.1 ports and prints one line:
//
//	PLAIN=<addr> TLS=<addr> REV1=<addr>
//
//   - PLAIN: IMAP4rev1+IMAP4rev2, STARTTLS offered (self-signed cert)
//   - TLS:   same server behind implicit TLS
//   - REV1:  a separate backend advertising IMAP4rev1 + LITERAL+ + UIDPLUS +
//     NAMESPACE only (no ESEARCH, no MOVE), to exercise classic responses
//     and client fallbacks
//
// Every backend has user "user" / password "pass" and mailboxes INBOX,
// Archive, Sent. The process exits when stdin is closed.
package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"fmt"
	"io"
	"log"
	"math/big"
	"net"
	"os"
	"time"

	"github.com/emersion/go-imap/v2"
	"github.com/emersion/go-imap/v2/imapserver"
	"github.com/emersion/go-imap/v2/imapserver/imapmemserver"
)

func newBackend() *imapmemserver.Server {
	mem := imapmemserver.New()
	u := imapmemserver.NewUser("user", "pass")
	for _, m := range []string{"INBOX", "Archive", "Sent"} {
		if err := u.Create(m, nil); err != nil {
			log.Fatal(err)
		}
	}
	mem.AddUser(u)
	return mem
}

func selfSigned() *tls.Config {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		log.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "localhost"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(24 * time.Hour),
		DNSNames:     []string{"localhost"},
		IPAddresses:  []net.IP{net.ParseIP("127.0.0.1")},
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		log.Fatal(err)
	}
	return &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: key}}}
}

func newServer(mem *imapmemserver.Server, caps imap.CapSet, tlsConfig *tls.Config) *imapserver.Server {
	var debug io.Writer
	if os.Getenv("MEMSERVER_DEBUG") != "" {
		debug = os.Stderr
	}
	return imapserver.New(&imapserver.Options{
		NewSession: func(*imapserver.Conn) (imapserver.Session, *imapserver.GreetingData, error) {
			return mem.NewSession(), nil, nil
		},
		Caps:         caps,
		TLSConfig:    tlsConfig,
		InsecureAuth: true,
		DebugWriter:  debug,
	})
}

func listen() net.Listener {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		log.Fatal(err)
	}
	return ln
}

func main() {
	tlsConfig := selfSigned()

	srv := newServer(newBackend(), imap.CapSet{imap.CapIMAP4rev1: {}, imap.CapIMAP4rev2: {}}, tlsConfig)
	plainLn := listen()
	tlsLn := tls.NewListener(listen(), tlsConfig)
	go srv.Serve(plainLn)
	go srv.Serve(tlsLn)

	rev1 := newServer(newBackend(), imap.CapSet{
		imap.CapIMAP4rev1:   {},
		imap.CapLiteralPlus: {},
		imap.CapUIDPlus:     {},
		imap.CapNamespace:   {},
	}, nil)
	rev1Ln := listen()
	go rev1.Serve(rev1Ln)

	fmt.Printf("PLAIN=%s TLS=%s REV1=%s\n", plainLn.Addr(), tlsLn.Addr(), rev1Ln.Addr())

	// Exit when the parent (an Erlang port) closes our stdin.
	io.Copy(io.Discard, os.Stdin)
	os.Exit(0)
}
