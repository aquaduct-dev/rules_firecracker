// Guest-side verifier and microbenchmark for RF-2 multi-drive support.
// Verifies virtio-blk serial exposure (/sys/block/vdX/serial), read-only
// image drives, Writeback flush, BLKDISCARD on Async vs Sync+discard drives,
// and measures guest-observed throughput on unlimited vs rate-limited drives.
package main

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

const (
	ioctlBLKDISCARD = 0x1277
	oDirect         = 0x4000 // O_DIRECT on x86_64 Linux
)

func trimRead(p string) string {
	b, err := os.ReadFile(p)
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(b))
}

func testDiscard(dev string) error {
	f, err := os.OpenFile(dev, os.O_RDWR, 0)
	if err != nil {
		return err
	}
	defer f.Close()
	var rng [2]uint64
	rng[0] = 0
	rng[1] = 1024 * 1024 // 1 MiB
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, f.Fd(), ioctlBLKDISCARD, uintptr(unsafe.Pointer(&rng[0])))
	if errno != 0 {
		return errno
	}
	return nil
}

// alignedBuf allocates a 4 KiB-aligned byte slice for O_DIRECT I/O.
func alignedBuf(size int) []byte {
	raw := make([]byte, size+4096)
	addr := uintptr(unsafe.Pointer(&raw[0]))
	off := int((4096 - (addr % 4096)) % 4096)
	return raw[off : off+size]
}

// benchSeqWrite writes totalMB in 1 MiB O_DIRECT chunks and calls fdatasync.
func benchSeqWrite(dev string, totalMB int) (float64, error) {
	fd, err := syscall.Open(dev, syscall.O_RDWR|oDirect, 0)
	if err != nil {
		return 0, fmt.Errorf("open O_DIRECT %s: %w", dev, err)
	}
	defer syscall.Close(fd)

	buf := alignedBuf(1024 * 1024)
	for i := 0; i < len(buf); i += 8 {
		binary.LittleEndian.PutUint64(buf[i:], uint64(i)^0x5a5a5a5a5a5a5a5a)
	}

	start := time.Now()
	for i := 0; i < totalMB; i++ {
		n, err := syscall.Pwrite(fd, buf, int64(i)*1024*1024)
		if err != nil {
			return 0, fmt.Errorf("pwrite %s mb %d: %w", dev, i, err)
		}
		if n != len(buf) {
			return 0, fmt.Errorf("short pwrite %s: %d", dev, n)
		}
	}
	if err := syscall.Fdatasync(fd); err != nil {
		return 0, fmt.Errorf("fdatasync %s: %w", dev, err)
	}
	elapsed := time.Since(start).Seconds()
	if elapsed <= 0 {
		elapsed = 1e-6
	}
	return float64(totalMB) / elapsed, nil
}

func verifyWriteReadFlush(dev string) error {
	fd, err := syscall.Open(dev, syscall.O_RDWR|oDirect, 0)
	if err != nil {
		return err
	}
	defer syscall.Close(fd)

	wbuf := alignedBuf(4096)
	copy(wbuf, []byte("SLAB_RF2_WRITEBACK_TEST_BLOCK"))
	if _, err := syscall.Pwrite(fd, wbuf, 0); err != nil {
		return err
	}
	if err := syscall.Fdatasync(fd); err != nil {
		return err
	}
	rbuf := alignedBuf(4096)
	if _, err := syscall.Pread(fd, rbuf, 0); err != nil {
		return err
	}
	if !bytes.Equal(wbuf, rbuf) {
		return fmt.Errorf("readback mismatch on %s", dev)
	}
	return nil
}

func main() {
	// Parse ofd.drive_map=<id>:<serial>,... from /proc/cmdline.
	cmdline := trimRead("/proc/cmdline")
	idToSerial := map[string]string{}
	for _, tok := range strings.Fields(cmdline) {
		if strings.HasPrefix(tok, "ofd.drive_map=") {
			for _, pair := range strings.Split(strings.TrimPrefix(tok, "ofd.drive_map="), ",") {
				id, ser, ok := strings.Cut(pair, ":")
				if ok && id != "" && ser != "" {
					idToSerial[id] = ser
				}
			}
		}
	}

	entries, err := filepath.Glob("/sys/block/vd*")
	if err != nil {
		fmt.Printf("DRIVES_FAIL glob: %v\n", err)
		os.Exit(1)
	}
	sort.Strings(entries)

	serialToDev := map[string]string{}
	for _, dir := range entries {
		name := filepath.Base(dir)
		serial := trimRead(filepath.Join(dir, "serial"))
		ro := trimRead(filepath.Join(dir, "ro"))
		sectorsStr := trimRead(filepath.Join(dir, "size"))
		sectors, _ := strconv.ParseInt(sectorsStr, 10, 64)
		mb := (sectors * 512) / (1024 * 1024)
		fmt.Printf("DRIVE_FOUND dev=/dev/%s serial=%s ro=%s mb=%d\n", name, serial, ro, mb)
		if serial != "" {
			serialToDev[serial] = "/dev/" + name
		}
	}

	bySerial := map[string]string{}
	for _, want := range []string{"nvme0", "hdd0", "sync0", "ro0"} {
		ser, ok := idToSerial[want]
		if !ok {
			fmt.Printf("DRIVES_FAIL missing %s in ofd.drive_map\n", want)
			os.Exit(1)
		}
		dev, ok := serialToDev[ser]
		if !ok {
			fmt.Printf("DRIVES_FAIL VIRTIO_BLK_T_GET_ID serial mismatch for %s (want %s)\n", want, ser)
			os.Exit(1)
		}
		bySerial[want] = dev
		fmt.Printf("DRIVE_MAPPED id=%s serial=%s dev=%s\n", want, ser, dev)
	}
	fmt.Println("DRIVES_SERIALS_OK")

	// Check ro0 is read-only.
	roName := filepath.Base(bySerial["ro0"])
	if roVal := trimRead(filepath.Join("/sys/block", roName, "ro")); roVal != "1" {
		fmt.Printf("DRIVES_FAIL ro0 expected ro=1 got %s\n", roVal)
		os.Exit(1)
	}
	fmt.Println("DRIVE_RO_OK")

	// Check Writeback write + fsync on nvme0 and sync0.
	if err := verifyWriteReadFlush(bySerial["nvme0"]); err != nil {
		fmt.Printf("DRIVES_FAIL nvme0 flush: %v\n", err)
		os.Exit(1)
	}
	if err := verifyWriteReadFlush(bySerial["sync0"]); err != nil {
		fmt.Printf("DRIVES_FAIL sync0 flush: %v\n", err)
		os.Exit(1)
	}
	fmt.Println("DRIVE_WRITEBACK_OK")

	// Check BLKDISCARD on Sync+discard vs Async (report both, require Sync+discard succeeds).
	if err := testDiscard(bySerial["sync0"]); err != nil {
		fmt.Printf("DRIVES_FAIL sync0 discard: %v\n", err)
		os.Exit(1)
	}
	fmt.Println("DRIVE_SYNC_DISCARD_OK")
	if err := testDiscard(bySerial["nvme0"]); err != nil {
		fmt.Printf("DRIVE_ASYNC_DISCARD_RESULT=unsupported(%v)\n", err)
	} else {
		fmt.Println("DRIVE_ASYNC_DISCARD_RESULT=supported")
	}

	// Benchmark nvme0 (unlimited) vs hdd0 (8 MiB/s rate-limited).
	nvmeMBps, err := benchSeqWrite(bySerial["nvme0"], 16)
	if err != nil {
		fmt.Printf("DRIVES_FAIL nvme0 bench: %v\n", err)
		os.Exit(1)
	}
	hddMBps, err := benchSeqWrite(bySerial["hdd0"], 20)
	if err != nil {
		fmt.Printf("DRIVES_FAIL hdd0 bench: %v\n", err)
		os.Exit(1)
	}
	fmt.Printf("BENCH_NVME0_MBPS=%.2f\n", nvmeMBps)
	fmt.Printf("BENCH_HDD0_MBPS=%.2f\n", hddMBps)

	// Token bucket starts full (8 MiB initial capacity) and refills at 8 MiB/s,
	// so 20 MiB takes ~1.5s-2.5s (effective ~8..13.5 MiB/s on a short burst).
	// Run a second sustained 16 MiB write after the bucket is drained to measure
	// steady-state rate within ±25% of 8 MiB/s.
	hddSteadyMBps, err := benchSeqWrite(bySerial["hdd0"], 16)
	if err != nil {
		fmt.Printf("DRIVES_FAIL hdd0 steady bench: %v\n", err)
		os.Exit(1)
	}
	fmt.Printf("BENCH_HDD0_STEADY_MBPS=%.2f\n", hddSteadyMBps)

	if hddSteadyMBps < 6.0 || hddSteadyMBps > 10.5 {
		fmt.Printf("DRIVES_FAIL hdd0 steady rate %.2f MiB/s outside [6.0, 10.5]\n", hddSteadyMBps)
		os.Exit(1)
	}
	if nvmeMBps <= hddSteadyMBps*2.0 {
		fmt.Printf("DRIVES_FAIL nvme0 (%.2f) not >2x faster than hdd0 (%.2f)\n", nvmeMBps, hddSteadyMBps)
		os.Exit(1)
	}
	fmt.Println("DRIVE_RATE_LIMITER_OK")
	fmt.Println("DRIVES_TEST_PASS")
}
