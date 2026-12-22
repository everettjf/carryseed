// SPDX-License-Identifier: GPL-3.0-or-later

package main

import (
	"bytes"
	"encoding/binary"
	"errors"
	"io"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"
)

// aaHeader makes an entry's header of the fields given, in order.
func aaHeader(magic string, fields ...[]byte) []byte {
	body := bytes.Join(fields, nil)
	h := append([]byte(magic), 0, 0)
	binary.LittleEndian.PutUint16(h[4:], uint16(6+len(body)))
	return append(h, body...)
}

func aaUint(key string, size int, v uint64) []byte {
	b := append([]byte(key), byte('0'+size))
	for i := 0; i < size; i++ {
		b = append(b, byte(v>>(8*i)))
	}
	return b
}

func aaString(key, s string) []byte {
	b := append([]byte(key), 'P', 0, 0)
	binary.LittleEndian.PutUint16(b[4:], uint16(len(s)))
	return append(b, s...)
}

func aaBlobField(key string, size uint32) []byte {
	b := append([]byte(key), 'B', 0, 0, 0, 0)
	binary.LittleEndian.PutUint32(b[4:], size)
	return b
}

func aaFile(magic, path string, mode uint64, data []byte) []byte {
	h := aaHeader(magic, aaUint("TYP", 1, 'F'), aaString("PAT", path), aaUint("MOD", 2, mode),
		append([]byte("MTMT"), make([]byte, 12)...), aaBlobField("XAT", 3), aaBlobField("DAT", uint32(len(data))))
	return append(append(h, "xat"...), data...)
}

// pbzStored is a pbz stream of the data in stored blocks of this size.
func pbzStored(algo byte, data []byte, block int) []byte {
	out := []byte{'p', 'b', 'z', algo}
	out = binary.BigEndian.AppendUint64(out, uint64(block))
	for len(data) > 0 {
		n := min(block, len(data))
		out = binary.BigEndian.AppendUint64(out, uint64(n))
		out = binary.BigEndian.AppendUint64(out, uint64(n))
		out, data = append(out, data[:n]...), data[n:]
	}
	return out
}

func TestArchiveEntries(t *testing.T) {
	var stream []byte
	stream = append(stream, aaHeader("YAA1", aaUint("TYP", 1, 'D'), aaString("PAT", "bin"), aaUint("MOD", 2, 0o755))...)
	stream = append(stream, aaFile("YAA1", "bin/sh", 0o4755, []byte("#!"))...)
	stream = append(stream, aaHeader("AA01", aaUint("TYP", 1, 'L'), aaString("PAT", "sh"), aaString("LNK", "bin/sh"))...)
	stream = append(stream, aaFile("YAA1", "empty", 0o644, nil)...)

	a := newAAReader(bytes.NewReader(stream))
	var got []string
	for {
		e, err := a.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			t.Fatal(err)
		}
		got = append(got, string(e.typ)+" "+e.path+" "+e.link)
		if e.path == "bin/sh" {
			if !e.hasMode || e.mode != 0o4755 || e.size("DAT") != 2 || e.size("XAT") != 3 {
				t.Errorf("bin/sh: %+v", e)
			}
			r, n, err := a.Blob("DAT") // past the XAT blob
			data, _ := io.ReadAll(r)
			if err != nil || n != 2 || string(data) != "#!" {
				t.Errorf("bin/sh data %q, %d, %v", data, n, err)
			}
		}
	}
	want := []string{"D bin ", "F bin/sh ", "L sh bin/sh", "F empty "}
	if len(got) != len(want) {
		t.Fatalf("entries %q, want %q", got, want)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Errorf("entry %d: %q, want %q", i, got[i], want[i])
		}
	}

	if _, err := newAAReader(bytes.NewReader([]byte("ZZZZ\x06\x00"))).Next(); err == nil {
		t.Error("a bad magic was read")
	}
	if _, err := newAAReader(bytes.NewReader(aaHeader("AA01", []byte("TYPq")))).Next(); err == nil {
		t.Error("a field of an unknown type was read")
	}
}

func TestPBZReader(t *testing.T) {
	data := bytes.Repeat([]byte("carryseed "), 1000)
	r, err := newPBZReader(bytes.NewReader(pbzStored('m', data, 256)), func(byte, []byte, []byte) error {
		return errors.New("stored blocks are not decoded")
	}, 4)
	if err != nil {
		t.Fatal(err)
	}
	if got, err := io.ReadAll(r); err != nil || !bytes.Equal(got, data) {
		t.Fatalf("read %d bytes, %v", len(got), err)
	}

	// A compressed block goes to the decoder; its failure is the reader's.
	stream := []byte("pbzm")
	stream = binary.BigEndian.AppendUint64(stream, 16)
	stream = binary.BigEndian.AppendUint64(stream, 16)
	stream = binary.BigEndian.AppendUint64(stream, 3)
	stream = append(stream, "abc"...)
	r, _ = newPBZReader(bytes.NewReader(stream), func(algo byte, src, dst []byte) error {
		if algo != 'm' || string(src) != "abc" || len(dst) != 16 {
			t.Errorf("decode %c %q into %d", algo, src, len(dst))
		}
		return errNoDecoder
	}, 2)
	if _, err := io.ReadAll(r); !errors.Is(err, errNoDecoder) {
		t.Errorf("decoder's failure: %v", err)
	}
}

// An OTA's payload, stored rather than compressed, written into a root with its hard links.
func TestOTAPayload(t *testing.T) {
	var inner []byte
	inner = append(inner, aaHeader("YAA1", aaUint("TYP", 1, 'D'), aaString("PAT", ""), aaUint("MOD", 2, 0o755))...)
	inner = append(inner, aaHeader("YAA1", aaUint("TYP", 1, 'D'), aaString("PAT", "usr"), aaUint("MOD", 2, 0o755))...)
	inner = append(inner, aaFile("YAA1", "usr/a", 0o755, []byte("one"))...)
	inner = append(inner, aaFile("YAA1", ".file", 0o644, nil)...)

	dest := t.TempDir()
	w := &otaWriter{otaOptions: otaOptions{skip: func(rel string) bool { return rel == ".file" }}, dest: dest, sem: make(chan struct{}, 2)}
	if err := w.payload(bytes.NewReader(pbzStored('m', inner, 64)), nil); err != nil {
		t.Fatal(err)
	}
	if err := w.links([]byte("=usr/a\n+usr/b\n")); err != nil {
		t.Fatal(err)
	}
	if err := w.finish(); err != nil {
		t.Fatal(err)
	}
	b, err := os.ReadFile(filepath.Join(dest, "usr/b"))
	if err != nil || string(b) != "one" {
		t.Errorf("usr/b: %q, %v", b, err)
	}
	if info, err := os.Stat(filepath.Join(dest, "usr/a")); err != nil || info.Mode().Perm() != 0o755 {
		t.Errorf("usr/a: %v, %v", info, err)
	}
	if _, err := os.Lstat(filepath.Join(dest, ".file")); !os.IsNotExist(err) {
		t.Errorf(".file was written: %v", err)
	}
	for _, bad := range []string{"../x", "/etc", "a/../../b"} {
		if _, err := safeRel(bad); err == nil {
			t.Errorf("%q passed as safe", bad)
		}
	}
	if err := w.links([]byte("=usr/a\n+../escape\n")); err == nil {
		t.Error("a link out of the root was made")
	}
}

// A pbz stream of blocks that say they are compressed: each `size` zeroes from four bytes.
func pbzCoded(blocks, size int) []byte {
	b := append([]byte("pbzm"), make([]byte, 8)...)
	for range blocks {
		b = binary.BigEndian.AppendUint64(b, uint64(size))
		b = binary.BigEndian.AppendUint64(b, 4)
		b = append(b, "code"...)
	}
	return b
}

func TestPBZHoldsNoMoreThanItsPlaces(t *testing.T) {
	const places, blocks = 3, 20
	var started atomic.Int32
	r, err := newPBZReader(bytes.NewReader(pbzCoded(blocks, 64)), func(byte, []byte, []byte) error {
		started.Add(1)
		return nil
	}, places)
	if err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 64)
	for i := range blocks {
		if _, err := io.ReadFull(r, buf); err != nil {
			t.Fatal(err)
		}
		// The one just read out, and those ahead of it.
		if n := int(started.Load()); n > i+places {
			t.Fatalf("%d blocks decoded with %d read and %d places", n, i+1, places)
		}
	}
	if _, err := r.Read(buf); err != io.EOF {
		t.Fatalf("after the last block: %v", err)
	}
	r.Close()
}

// Nothing reads the source or decodes once Close is back, however much was left.
func TestPBZClose(t *testing.T) {
	var after atomic.Bool
	whole := bytes.NewReader(pbzCoded(50, 64))
	stream := readerFunc(func(p []byte) (int, error) {
		if after.Load() {
			t.Error("read after Close")
		}
		return whole.Read(p)
	})
	r, err := newPBZReader(stream, func(byte, []byte, []byte) error {
		time.Sleep(time.Millisecond)
		if after.Load() {
			t.Error("decoding after Close")
		}
		return nil
	}, 4)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := r.Read(make([]byte, 1)); err != nil {
		t.Fatal(err)
	}
	r.Close()
	after.Store(true)
	time.Sleep(5 * time.Millisecond)
}

func TestPBZCutShort(t *testing.T) {
	whole := pbzCoded(2, 64)
	for _, cut := range []int{len(whole) - 1, len(whole) - 4, len(whole) - 10} {
		r, err := newPBZReader(bytes.NewReader(whole[:cut]), func(byte, []byte, []byte) error { return nil }, 4)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := io.ReadAll(r); !errors.Is(err, io.ErrUnexpectedEOF) {
			t.Errorf("cut at %d of %d: %v", cut, len(whole), err)
		}
		r.Close()
	}
}

type readerFunc func([]byte) (int, error)

func (f readerFunc) Read(p []byte) (int, error) { return f(p) }
