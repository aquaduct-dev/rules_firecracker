// Minimal ublk control-plane smoke test for RF-1 / RF-8.
// Opens /dev/ublk-control, sets up an io_uring (IORING_SETUP_SQE128), issues
// UBLK_CMD_ADD_DEV with UBLK_F_USER_RECOVERY | UBLK_F_USER_RECOVERY_REISSUE |
// UBLK_F_URING_CMD_COMP_IN_TASK, checks /dev/ublkc0 and UBLK_CMD_GET_DEV_INFO,
// and cleanly removes the device with UBLK_CMD_DEL_DEV.
package main

import (
	"encoding/binary"
	"fmt"
	"os"
	"sync/atomic"
	"syscall"
	"unsafe"
)

const (
	sysIoUringSetup = 425
	sysIoUringEnter = 426

	ioringSetupSQE128    = 1 << 10
	ioringOpUringCmd     = 46
	ioringEnterGetEvents = 1 << 0
	ioringOffSQRing      = 0
	ioringOffCQRing      = 0x8000000
	ioringOffSQEs        = 0x10000000

	ublkCmdGetDevInfo = 0x02
	ublkCmdAddDev     = 0x04
	ublkCmdDelDev     = 0x05

	ublkFUringCmdCompInTask  = 1 << 1
	ublkFUserRecovery        = 1 << 3
	ublkFUserRecoveryReissue = 1 << 4
)

type ioSqringOffsets struct {
	head        uint32
	tail        uint32
	ringMask    uint32
	ringEntries uint32
	flags       uint32
	dropped     uint32
	array       uint32
	resv1       uint32
	resv2       uint64
}

type ioCqringOffsets struct {
	head        uint32
	tail        uint32
	ringMask    uint32
	ringEntries uint32
	overflow    uint32
	cqes        uint32
	flags       uint32
	resv1       uint32
	resv2       uint64
}

type ioUringParams struct {
	sqEntries    uint32
	cqEntries    uint32
	flags        uint32
	sqThreadCPU  uint32
	sqThreadIdle uint32
	features     uint32
	wqFd         uint32
	resv         [3]uint32
	sqOff        ioSqringOffsets
	cqOff        ioCqringOffsets
}

type ioUringCQE struct {
	userData uint64
	res      int32
	flags    uint32
}

type ublksrvCtrlCmd struct {
	devID   uint32
	queueID uint16
	len     uint16
	addr    uint64
	data    [2]uint64
}

type ublksrvCtrlDevInfo struct {
	nrHwQueues    uint16
	queueDepth    uint16
	state         uint16
	pad0          uint16
	maxIOBufBytes uint32
	devID         uint32
	ublksrvPid    int32
	pad1          uint32
	flags         uint64
	ublksrvFlags  uint64
	reserved0     uint64
	reserved1     uint64
	reserved2     uint64
}

type ublkRing struct {
	ringFd int
	sqRing []byte
	cqRing []byte
	sqes   []byte
	params ioUringParams
}

func newUblkRing() (*ublkRing, error) {
	var p ioUringParams
	p.flags = ioringSetupSQE128
	fd, _, errno := syscall.Syscall(sysIoUringSetup, 8, uintptr(unsafe.Pointer(&p)), 0)
	if errno != 0 {
		return nil, fmt.Errorf("io_uring_setup: %v", errno)
	}
	r := &ublkRing{ringFd: int(fd), params: p}

	sqSz := int(p.sqOff.array + p.sqEntries*4)
	cqSz := int(p.cqOff.cqes + p.cqEntries*16)
	sqRing, err := syscall.Mmap(r.ringFd, ioringOffSQRing, sqSz, syscall.PROT_READ|syscall.PROT_WRITE, syscall.MAP_SHARED|syscall.MAP_POPULATE)
	if err != nil {
		return nil, fmt.Errorf("mmap sq_ring: %w", err)
	}
	cqRing, err := syscall.Mmap(r.ringFd, ioringOffCQRing, cqSz, syscall.PROT_READ|syscall.PROT_WRITE, syscall.MAP_SHARED|syscall.MAP_POPULATE)
	if err != nil {
		return nil, fmt.Errorf("mmap cq_ring: %w", err)
	}
	sqes, err := syscall.Mmap(r.ringFd, ioringOffSQEs, int(p.sqEntries)*128, syscall.PROT_READ|syscall.PROT_WRITE, syscall.MAP_SHARED|syscall.MAP_POPULATE)
	if err != nil {
		return nil, fmt.Errorf("mmap sqes: %w", err)
	}
	r.sqRing = sqRing
	r.cqRing = cqRing
	r.sqes = sqes
	return r, nil
}

func (r *ublkRing) submitCmd(ctrlFd int, cmdOp uint32, cmd ublksrvCtrlCmd) (int32, error) {
	sqTailPtr := (*uint32)(unsafe.Pointer(&r.sqRing[r.params.sqOff.tail]))
	sqMask := *(*uint32)(unsafe.Pointer(&r.sqRing[r.params.sqOff.ringMask]))
	tail := atomic.LoadUint32(sqTailPtr)
	idx := tail & sqMask

	sqe := r.sqes[idx*128 : (idx+1)*128]
	for i := range sqe {
		sqe[i] = 0
	}
	sqe[0] = ioringOpUringCmd
	binary.LittleEndian.PutUint32(sqe[4:8], uint32(ctrlFd))
	binary.LittleEndian.PutUint32(sqe[8:12], cmdOp)
	binary.LittleEndian.PutUint64(sqe[32:40], uint64(cmdOp))
	// Copy ublksrv_ctrl_cmd (32 bytes) into sqe.cmd at offset 48.
	binary.LittleEndian.PutUint32(sqe[48:52], cmd.devID)
	binary.LittleEndian.PutUint16(sqe[52:54], cmd.queueID)
	binary.LittleEndian.PutUint16(sqe[54:56], cmd.len)
	binary.LittleEndian.PutUint64(sqe[56:64], cmd.addr)
	binary.LittleEndian.PutUint64(sqe[64:72], cmd.data[0])
	binary.LittleEndian.PutUint64(sqe[72:80], cmd.data[1])

	arrOff := r.params.sqOff.array + idx*4
	*(*uint32)(unsafe.Pointer(&r.sqRing[arrOff])) = idx
	atomic.StoreUint32(sqTailPtr, tail+1)

	_, _, errno := syscall.Syscall6(sysIoUringEnter, uintptr(r.ringFd), 1, 1, ioringEnterGetEvents, 0, 0)
	if errno != 0 {
		return 0, fmt.Errorf("io_uring_enter(cmd=0x%x): %v", cmdOp, errno)
	}

	cqHeadPtr := (*uint32)(unsafe.Pointer(&r.cqRing[r.params.cqOff.head]))
	cqMask := *(*uint32)(unsafe.Pointer(&r.cqRing[r.params.cqOff.ringMask]))
	head := atomic.LoadUint32(cqHeadPtr)
	cqeIdx := head & cqMask
	cqeOff := r.params.cqOff.cqes + cqeIdx*16
	cqe := (*ioUringCQE)(unsafe.Pointer(&r.cqRing[cqeOff]))
	res := cqe.res
	atomic.StoreUint32(cqHeadPtr, head+1)
	return res, nil
}

func main() {
	ctrl, err := os.OpenFile("/dev/ublk-control", os.O_RDWR, 0)
	if err != nil {
		fmt.Printf("UBLK_SMOKE_FAIL open /dev/ublk-control: %v\n", err)
		os.Exit(1)
	}
	defer ctrl.Close()

	ring, err := newUblkRing()
	if err != nil {
		fmt.Printf("UBLK_SMOKE_FAIL %v\n", err)
		os.Exit(1)
	}

	wantFlags := uint64(ublkFUserRecovery | ublkFUserRecoveryReissue | ublkFUringCmdCompInTask)
	info := ublksrvCtrlDevInfo{
		nrHwQueues:    1,
		queueDepth:    64,
		maxIOBufBytes: 512 * 1024,
		devID:         0xffffffff, // let kernel assign dev_id 0
		flags:         wantFlags,
	}

	addCmd := ublksrvCtrlCmd{
		devID:   0xffffffff,
		queueID: 0xffff,
		len:     uint16(unsafe.Sizeof(info)),
		addr:    uint64(uintptr(unsafe.Pointer(&info))),
	}
	res, err := ring.submitCmd(int(ctrl.Fd()), ublkCmdAddDev, addCmd)
	if err != nil || res < 0 {
		fmt.Printf("UBLK_SMOKE_FAIL ADD_DEV res=%d err=%v\n", res, err)
		os.Exit(1)
	}
	devID := info.devID
	fmt.Printf("UBLK_ADD_DEV_OK dev_id=%d flags=0x%x\n", devID, info.flags)

	// Verify /dev/ublkc<devID> exists.
	cdev := fmt.Sprintf("/dev/ublkc%d", devID)
	if _, err := os.Stat(cdev); err != nil {
		fmt.Printf("UBLK_SMOKE_FAIL missing %s: %v\n", cdev, err)
		os.Exit(1)
	}

	// Query back via UBLK_CMD_GET_DEV_INFO and verify recovery flags stuck.
	var got ublksrvCtrlDevInfo
	getCmd := ublksrvCtrlCmd{
		devID:   devID,
		queueID: 0xffff,
		len:     uint16(unsafe.Sizeof(got)),
		addr:    uint64(uintptr(unsafe.Pointer(&got))),
	}
	res, err = ring.submitCmd(int(ctrl.Fd()), ublkCmdGetDevInfo, getCmd)
	if err != nil || res < 0 {
		fmt.Printf("UBLK_SMOKE_FAIL GET_DEV_INFO res=%d err=%v\n", res, err)
		os.Exit(1)
	}
	if got.flags&wantFlags != wantFlags {
		fmt.Printf("UBLK_SMOKE_FAIL flags mismatch got=0x%x want=0x%x\n", got.flags, wantFlags)
		os.Exit(1)
	}
	fmt.Printf("UBLK_RECOVERY_FLAGS_OK dev_id=%d flags=0x%x\n", got.devID, got.flags)

	// Cleanly delete the ublk device.
	delCmd := ublksrvCtrlCmd{
		devID:   devID,
		queueID: 0xffff,
	}
	res, err = ring.submitCmd(int(ctrl.Fd()), ublkCmdDelDev, delCmd)
	if err != nil || res < 0 {
		fmt.Printf("UBLK_SMOKE_FAIL DEL_DEV res=%d err=%v\n", res, err)
		os.Exit(1)
	}
	fmt.Println("UBLK_SMOKE_OK")
}
