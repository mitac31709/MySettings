package main

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"syscall"
	"time"
	"unsafe"
)

const (
	atFDCWD           = -100
	atSymlinkNoFollow = 0x100
)

type inoKey struct {
	dev uint64
	ino uint64
}

type dirRecord struct {
	curDst   string
	origMode uint32
	atim     syscall.Timespec
	mtim     syscall.Timespec
	curSrc   string
}

func utimensatNoFollow(path string, atim, mtim syscall.Timespec) error {
	p, err := syscall.BytePtrFromString(path)
	if err != nil {
		return err
	}
	dirfd := atFDCWD
	ts := [2]syscall.Timespec{atim, mtim}
	_, _, errno := syscall.Syscall6(
		syscall.SYS_UTIMENSAT,
		uintptr(dirfd),
		uintptr(unsafe.Pointer(p)),
		uintptr(unsafe.Pointer(&ts[0])),
		uintptr(atSymlinkNoFollow),
		0,
		0,
	)
	if errno != 0 {
		return errno
	}
	return nil
}

func llistxattr(path string) ([]string, error) {
	p, err := syscall.BytePtrFromString(path)
	if err != nil {
		return nil, err
	}
	sz, _, errno := syscall.Syscall(syscall.SYS_LLISTXATTR, uintptr(unsafe.Pointer(p)), 0, 0)
	if errno != 0 {
		return nil, errno
	}
	if sz == 0 {
		return nil, nil
	}
	buf := make([]byte, sz)
	sz, _, errno = syscall.Syscall(syscall.SYS_LLISTXATTR, uintptr(unsafe.Pointer(p)), uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)))
	if errno != 0 {
		return nil, errno
	}
	var names []string
	start := 0
	for i := 0; i < int(sz); i++ {
		if buf[i] == 0 {
			if i > start {
				names = append(names, string(buf[start:i]))
			}
			start = i + 1
		}
	}
	return names, nil
}

func lgetxattr(path, name string) ([]byte, error) {
	p, err := syscall.BytePtrFromString(path)
	if err != nil {
		return nil, err
	}
	n, err := syscall.BytePtrFromString(name)
	if err != nil {
		return nil, err
	}
	sz, _, errno := syscall.Syscall6(syscall.SYS_LGETXATTR, uintptr(unsafe.Pointer(p)), uintptr(unsafe.Pointer(n)), 0, 0, 0, 0)
	if errno != 0 {
		return nil, errno
	}
	if sz == 0 {
		return []byte{}, nil
	}
	buf := make([]byte, sz)
	sz, _, errno = syscall.Syscall6(syscall.SYS_LGETXATTR, uintptr(unsafe.Pointer(p)), uintptr(unsafe.Pointer(n)), uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)), 0, 0)
	if errno != 0 {
		return nil, errno
	}
	return buf[:sz], nil
}

func lsetxattr(path, name string, val []byte) error {
	p, err := syscall.BytePtrFromString(path)
	if err != nil {
		return err
	}
	n, err := syscall.BytePtrFromString(name)
	if err != nil {
		return err
	}
	var vp uintptr
	if len(val) > 0 {
		vp = uintptr(unsafe.Pointer(&val[0]))
	}
	_, _, errno := syscall.Syscall6(syscall.SYS_LSETXATTR, uintptr(unsafe.Pointer(p)), uintptr(unsafe.Pointer(n)), vp, uintptr(len(val)), 0, 0)
	if errno != 0 {
		return errno
	}
	return nil
}

func copyXattrsBestEffort(srcPath, dstPath string) {
	names, err := llistxattr(srcPath)
	if err != nil {
		return
	}
	for _, name := range names {
		if val, err := lgetxattr(srcPath, name); err == nil {
			_ = lsetxattr(dstPath, name, val)
		}
	}
}

func chmodMinURWX(path string, mode uint32) error {
	if (mode & 0o700) != 0o700 {
		return syscall.Chmod(path, mode|0o700)
	}
	return nil
}

func rmtreeForce(path string) error {
	stack := []string{path}
	var dirs []string
	for len(stack) > 0 {
		cur := stack[len(stack)-1]
		stack = stack[:len(stack)-1]

		var st syscall.Stat_t
		if err := syscall.Lstat(cur, &st); err != nil {
			if errors.Is(err, syscall.ENOENT) {
				continue
			}
			return err
		}
		if (st.Mode & syscall.S_IFMT) != syscall.S_IFDIR {
			if err := syscall.Unlink(cur); err != nil && !errors.Is(err, syscall.ENOENT) {
				return err
			}
			continue
		}
		if err := chmodMinURWX(cur, st.Mode&0o7777); err != nil {
			return err
		}
		dirs = append(dirs, cur)
		entries, err := os.ReadDir(cur)
		if err != nil {
			return err
		}
		for _, e := range entries {
			child := filepath.Join(cur, e.Name())
			if e.Type().IsDir() {
				stack = append(stack, child)
			} else {
				if err := syscall.Unlink(child); err != nil {
					if errors.Is(err, syscall.EACCES) || errors.Is(err, syscall.EPERM) {
						_ = syscall.Chmod(cur, 0o700)
						err = syscall.Unlink(child)
					}
					if err != nil && !errors.Is(err, syscall.ENOENT) {
						return err
					}
				}
			}
		}
	}
	for i := len(dirs) - 1; i >= 0; i-- {
		if err := syscall.Rmdir(dirs[i]); err != nil && !errors.Is(err, syscall.ENOENT) {
			return err
		}
	}
	return nil
}

func removeExistingNonDirTarget(path string) error {
	var st syscall.Stat_t
	if err := syscall.Lstat(path, &st); err != nil {
		if errors.Is(err, syscall.ENOENT) {
			return nil
		}
		return err
	}
	if (st.Mode & syscall.S_IFMT) == syscall.S_IFDIR {
		return rmtreeForce(path)
	}
	return syscall.Unlink(path)
}

func copyFileContent(srcPath, dstPath string, mode uint32) error {
	in, err := os.Open(srcPath)
	if err != nil {
		if errors.Is(err, os.ErrPermission) {
			_ = syscall.Chmod(srcPath, mode|0o400)
			in, err = os.Open(srcPath)
		}
		if err != nil {
			return err
		}
	}
	defer in.Close()

	out, err := os.OpenFile(dstPath, os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	_, cerr := io.Copy(out, in)
	scerr := out.Close()
	if cerr != nil {
		return cerr
	}
	return scerr
}

func moveCrossFS(srcPath, dstPath string, linkMap map[inoKey]string) error {
	var st syscall.Stat_t
	if err := syscall.Lstat(srcPath, &st); err != nil {
		return err
	}
	mode := st.Mode & 0o7777
	if err := removeExistingNonDirTarget(dstPath); err != nil {
		return err
	}

	ftype := st.Mode & syscall.S_IFMT
	if ftype == syscall.S_IFLNK {
		target, err := os.Readlink(srcPath)
		if err != nil {
			return err
		}
		if err := os.Symlink(target, dstPath); err != nil {
			return err
		}
		_ = utimensatNoFollow(dstPath, st.Atim, st.Mtim)
		return syscall.Unlink(srcPath)
	}

	key := inoKey{dev: uint64(st.Dev), ino: st.Ino}
	if prev, ok := linkMap[key]; ok {
		if err := os.Link(prev, dstPath); err == nil {
			return syscall.Unlink(srcPath)
		}
	}

	if ftype == syscall.S_IFREG {
		dstParent := filepath.Dir(dstPath)
		if dstParent == "" {
			dstParent = "."
		}
		tmpFile, err := os.CreateTemp(dstParent, ".restore-tmp-*")
		if err != nil {
			return err
		}
		tmpPath := tmpFile.Name()
		_ = tmpFile.Close()
		if err := copyFileContent(srcPath, tmpPath, mode); err != nil {
			_ = os.Remove(tmpPath)
			return err
		}
		copyXattrsBestEffort(srcPath, tmpPath)
		if err := utimensatNoFollow(tmpPath, st.Atim, st.Mtim); err != nil {
			_ = os.Remove(tmpPath)
			return err
		}
		if err := syscall.Chmod(tmpPath, mode); err != nil {
			_ = os.Remove(tmpPath)
			return err
		}
		if err := os.Rename(tmpPath, dstPath); err != nil {
			_ = os.Remove(tmpPath)
			return err
		}
		if st.Nlink > 1 {
			linkMap[key] = dstPath
		}
		return syscall.Unlink(srcPath)
	}

	if ftype == syscall.S_IFIFO {
		if err := syscall.Mkfifo(dstPath, mode); err != nil {
			return err
		}
		_ = utimensatNoFollow(dstPath, st.Atim, st.Mtim)
		_ = syscall.Chmod(dstPath, mode)
		return syscall.Unlink(srcPath)
	}

	// Character/block devices or sockets: replicate node if permitted.
	if err := syscall.Mknod(dstPath, st.Mode, int(st.Rdev)); err == nil {
		_ = utimensatNoFollow(dstPath, st.Atim, st.Mtim)
		_ = syscall.Chmod(dstPath, mode)
	}
	return syscall.Unlink(srcPath)
}

func isStderrTTY() bool {
	st, err := os.Stderr.Stat()
	if err != nil {
		return false
	}
	return (st.Mode() & os.ModeCharDevice) != 0
}

func runMoveTree(srcArg, dstArg, protectArg string) error {
	srcRoot, err := filepath.Abs(srcArg)
	if err != nil {
		return err
	}
	dstRoot, err := filepath.Abs(dstArg)
	if err != nil {
		return err
	}
	protectAbs := ""
	if protectArg != "" {
		protectAbs, err = filepath.Abs(protectArg)
		if err != nil {
			return err
		}
	}
	forceExdev := os.Getenv("_RESTORE_TEST_FORCE_EXDEV") == "1"

	var stSrcRoot syscall.Stat_t
	if err := syscall.Lstat(srcRoot, &stSrcRoot); err != nil {
		return nil
	}
	if (stSrcRoot.Mode & syscall.S_IFMT) != syscall.S_IFDIR {
		return nil
	}

	// Ensure root destination exists as a real directory (not a symlink or file).
	var stRootDst syscall.Stat_t
	if err := syscall.Lstat(dstRoot, &stRootDst); err != nil {
		if errors.Is(err, syscall.ENOENT) {
			if err := os.MkdirAll(dstRoot, 0o700); err != nil {
				return err
			}
		} else {
			return err
		}
	} else if (stRootDst.Mode & syscall.S_IFMT) != syscall.S_IFDIR {
		if err := syscall.Unlink(dstRoot); err != nil {
			return err
		}
		if err := os.MkdirAll(dstRoot, 0o700); err != nil {
			return err
		}
	}

	isTTY := isStderrTTY()
	lastReport := time.Now()
	reportedInline := false
	movedFiles := 0
	movedDirs := 0
	var dirRecords []dirRecord
	linkMap := make(map[inoKey]string)

	maybeReport := func() {
		now := time.Now()
		if now.Sub(lastReport) < 1500*time.Millisecond {
			return
		}
		if isTTY {
			fmt.Fprintf(os.Stderr, "\r  移動中: ファイル %d 件・ディレクトリ %d 件...", movedFiles, movedDirs)
			reportedInline = true
		} else {
			fmt.Fprintf(os.Stderr, "  移動中: ファイル %d 件・ディレクトリ %d 件...\n", movedFiles, movedDirs)
		}
		lastReport = now
	}

	moveEntry := func(srcPath, dstPath string) error {
		if protectAbs != "" {
			if absDst, err := filepath.Abs(dstPath); err == nil && absDst == protectAbs {
				return removeExistingNonDirTarget(srcPath)
			}
		}
		if forceExdev {
			return moveCrossFS(srcPath, dstPath, linkMap)
		}
		err := syscall.Rename(srcPath, dstPath)
		if err == nil {
			return nil
		}
		if errors.Is(err, syscall.EISDIR) || errors.Is(err, syscall.ENOTEMPTY) || errors.Is(err, syscall.EEXIST) {
			if rerr := rmtreeForce(dstPath); rerr != nil {
				return rerr
			}
			err = syscall.Rename(srcPath, dstPath)
			if err == nil {
				return nil
			}
		}
		if errors.Is(err, syscall.EXDEV) {
			return moveCrossFS(srcPath, dstPath, linkMap)
		}
		return err
	}

	type pair struct{ src, dst string }
	stack := []pair{{srcRoot, dstRoot}}
	for len(stack) > 0 {
		cur := stack[len(stack)-1]
		stack = stack[:len(stack)-1]

		if cur.dst != dstRoot && protectAbs != "" {
			if absDst, err := filepath.Abs(cur.dst); err == nil && absDst == protectAbs {
				if err := rmtreeForce(cur.src); err != nil {
					return err
				}
				continue
			}
		}

		var stSrc syscall.Stat_t
		if err := syscall.Lstat(cur.src, &stSrc); err != nil {
			return err
		}
		origMode := stSrc.Mode & 0o7777
		if err := chmodMinURWX(cur.src, origMode); err != nil {
			return err
		}

		if cur.dst != dstRoot {
			var stDst syscall.Stat_t
			if err := syscall.Lstat(cur.dst, &stDst); err != nil {
				if errors.Is(err, syscall.ENOENT) {
					if err := syscall.Mkdir(cur.dst, 0o700); err != nil {
						return err
					}
				} else {
					return err
				}
			} else if (stDst.Mode & syscall.S_IFMT) != syscall.S_IFDIR {
				if err := syscall.Unlink(cur.dst); err != nil {
					return err
				}
				if err := syscall.Mkdir(cur.dst, 0o700); err != nil {
					return err
				}
			} else {
				if err := chmodMinURWX(cur.dst, stDst.Mode&0o7777); err != nil {
					return err
				}
			}
		} else {
			var stDst syscall.Stat_t
			if err := syscall.Lstat(cur.dst, &stDst); err != nil {
				return err
			}
			if err := chmodMinURWX(cur.dst, stDst.Mode&0o7777); err != nil {
				return err
			}
		}

		dirRecords = append(dirRecords, dirRecord{
			curDst:   cur.dst,
			origMode: origMode,
			atim:     stSrc.Atim,
			mtim:     stSrc.Mtim,
			curSrc:   cur.src,
		})
		movedDirs++
		maybeReport()

		entries, err := os.ReadDir(cur.src)
		if err != nil {
			return err
		}
		var subDirs []string
		var nonDirs []string
		for _, e := range entries {
			if e.Type().IsDir() {
				subDirs = append(subDirs, e.Name())
			} else {
				nonDirs = append(nonDirs, e.Name())
			}
		}
		for _, name := range nonDirs {
			if err := moveEntry(filepath.Join(cur.src, name), filepath.Join(cur.dst, name)); err != nil {
				return err
			}
			movedFiles++
			maybeReport()
		}
		for i := len(subDirs) - 1; i >= 0; i-- {
			name := subDirs[i]
			stack = append(stack, pair{
				src: filepath.Join(cur.src, name),
				dst: filepath.Join(cur.dst, name),
			})
		}
	}

	for i := len(dirRecords) - 1; i >= 0; i-- {
		rec := dirRecords[i]
		if err := utimensatNoFollow(rec.curDst, rec.atim, rec.mtim); err != nil {
			return err
		}
		if err := syscall.Chmod(rec.curDst, rec.origMode); err != nil {
			return err
		}
		if err := syscall.Rmdir(rec.curSrc); err != nil {
			return err
		}
	}

	if isTTY && reportedInline {
		fmt.Fprintf(os.Stderr, "\r  移動完了: ファイル %d 件・ディレクトリ %d 件          \n", movedFiles, movedDirs)
	} else {
		fmt.Fprintf(os.Stderr, "  移動完了: ファイル %d 件・ディレクトリ %d 件\n", movedFiles, movedDirs)
	}
	return nil
}
