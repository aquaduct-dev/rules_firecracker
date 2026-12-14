// Guest-side HTTP control agent for tests/fcctl (RF-3 / RF-8).
// Exposes /ping, /probe?peer=<ip>, /drive/write, /drive/read, and /drive/bench
// over HTTP on :9000 so the host test can verify pause/resume, live drive rate
// patching, drive swap, kill+restart with persistent drives, netem/rate, and
// group + pairwise asymmetric bridge partitions.
package main

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

const oDirect = 0x4000

func alignedBuf(size int) []byte {
	raw := make([]byte, size+4096)
	addr := uintptr(unsafe.Pointer(&raw[0]))
	off := int((4096 - (addr % 4096)) % 4096)
	return raw[off : off+size]
}

func devBySerial(want string) (string, error) {
	// Resolve logical drive_id via ofd.drive_map=<id>:<serial>,... from /proc/cmdline,
	// falling back to matching /sys/block/vd*/serial directly.
	targetSerial := want
	if cmdline, err := os.ReadFile("/proc/cmdline"); err == nil {
		for _, tok := range strings.Fields(string(cmdline)) {
			if strings.HasPrefix(tok, "ofd.drive_map=") {
				for _, pair := range strings.Split(strings.TrimPrefix(tok, "ofd.drive_map="), ",") {
					id, ser, ok := strings.Cut(pair, ":")
					if ok && id == want && ser != "" {
						targetSerial = ser
					}
				}
			}
		}
	}
	dirs, err := filepath.Glob("/sys/block/vd*")
	if err != nil {
		return "", err
	}
	for _, d := range dirs {
		b, err := os.ReadFile(filepath.Join(d, "serial"))
		if err == nil && strings.TrimSpace(string(b)) == targetSerial {
			return "/dev/" + filepath.Base(d), nil
		}
	}
	return "", fmt.Errorf("drive with id/serial %q (%q) not found", want, targetSerial)
}

func main() {
	startTime := time.Now()

	http.HandleFunc("/ping", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintf(w, "PONG %d\n", time.Since(startTime).Milliseconds())
	})

	http.HandleFunc("/probe", func(w http.ResponseWriter, r *http.Request) {
		peer := r.URL.Query().Get("peer")
		if peer == "" {
			http.Error(w, "missing peer", http.StatusBadRequest)
			return
		}
		client := &http.Client{Timeout: 1500 * time.Millisecond}
		t0 := time.Now()
		resp, err := client.Get("http://" + peer + ":9000/ping")
		if err != nil {
			http.Error(w, "ERR "+err.Error(), http.StatusBadGateway)
			return
		}
		defer resp.Body.Close()
		body, _ := io.ReadAll(resp.Body)
		fmt.Fprintf(w, "OK rtt_ms=%d body=%s", time.Since(t0).Milliseconds(), strings.TrimSpace(string(body)))
	})

	http.HandleFunc("/drive/write", func(w http.ResponseWriter, r *http.Request) {
		serial := r.URL.Query().Get("serial")
		val := r.URL.Query().Get("val")
		dev, err := devBySerial(serial)
		if err != nil {
			http.Error(w, err.Error(), http.StatusNotFound)
			return
		}
		fd, err := syscall.Open(dev, syscall.O_RDWR|oDirect, 0)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		defer syscall.Close(fd)
		buf := alignedBuf(4096)
		copy(buf, []byte(val))
		if _, err := syscall.Pwrite(fd, buf, 0); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		if err := syscall.Fdatasync(fd); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		fmt.Fprintf(w, "WROTE %s\n", dev)
	})

	http.HandleFunc("/drive/read", func(w http.ResponseWriter, r *http.Request) {
		serial := r.URL.Query().Get("serial")
		dev, err := devBySerial(serial)
		if err != nil {
			http.Error(w, err.Error(), http.StatusNotFound)
			return
		}
		fd, err := syscall.Open(dev, syscall.O_RDONLY|oDirect, 0)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		defer syscall.Close(fd)
		buf := alignedBuf(4096)
		if _, err := syscall.Pread(fd, buf, 0); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		trimmed := bytes.TrimRight(buf, "\x00")
		fmt.Fprintf(w, "%s\n", string(trimmed))
	})

	http.HandleFunc("/drive/bench", func(w http.ResponseWriter, r *http.Request) {
		serial := r.URL.Query().Get("serial")
		mb, _ := strconv.Atoi(r.URL.Query().Get("mb"))
		if mb <= 0 {
			mb = 12
		}
		dev, err := devBySerial(serial)
		if err != nil {
			http.Error(w, err.Error(), http.StatusNotFound)
			return
		}
		fd, err := syscall.Open(dev, syscall.O_RDWR|oDirect, 0)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		defer syscall.Close(fd)
		buf := alignedBuf(1024 * 1024)
		for i := 0; i < len(buf); i += 8 {
			binary.LittleEndian.PutUint64(buf[i:], uint64(i))
		}
		t0 := time.Now()
		for i := 0; i < mb; i++ {
			if _, err := syscall.Pwrite(fd, buf, int64(i)*1024*1024); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
		}
		if err := syscall.Fdatasync(fd); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		elapsed := time.Since(t0).Seconds()
		if elapsed <= 0 {
			elapsed = 1e-6
		}
		fmt.Fprintf(w, "%.2f\n", float64(mb)/elapsed)
	})

	fmt.Println("FCCTL_AGENT_LISTENING :9000")
	if err := http.ListenAndServe(":9000", nil); err != nil {
		fmt.Printf("FCCTL_AGENT_ERR %v\n", err)
		os.Exit(1)
	}
}
