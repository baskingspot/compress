// Command bzip2-go is the Go reference decoder behind `just bzip2-oracle`: it
// decodes one bzip2 stream with the standard library's compress/bzip2 and
// writes the plaintext to stdout.
//
// Go's reader walks concatenated streams and rejects trailing bytes; a stream
// written by this package is one stream with no trailing bytes, so any
// refusal is a conformance failure. There is no encoder in the Go standard
// library, so this seat is decode-only.
//
// Usage:
//
//	bzip2-go decode <stream-file>
//
// Exit 0 on success, 1 on a codec error, 2 on a usage error.
package main

import (
	"bytes"
	stdbzip2 "compress/bzip2"
	"fmt"
	"io"
	"os"
)

func fail(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "bzip2-go: "+format+"\n", args...)
	os.Exit(1)
}

func usage() {
	fmt.Fprintln(os.Stderr, "usage: bzip2-go decode <stream-file>")
	os.Exit(2)
}

func main() {
	if len(os.Args) < 3 {
		usage()
	}
	switch os.Args[1] {
	case "decode":
		if len(os.Args) != 3 {
			usage()
		}
		decode(os.Args[2])
	default:
		usage()
	}
}

// decode writes the reader's bytes for one stream to stdout; a refusal exits
// 1 with the reader's own error.
func decode(streamPath string) {
	stream, err := os.ReadFile(streamPath)
	if err != nil {
		fail("read stream: %v", err)
	}
	got, err := io.ReadAll(stdbzip2.NewReader(bytes.NewReader(stream)))
	if err != nil {
		fail("decode: %v", err)
	}
	if _, err := os.Stdout.Write(got); err != nil {
		fail("write stdout: %v", err)
	}
}
