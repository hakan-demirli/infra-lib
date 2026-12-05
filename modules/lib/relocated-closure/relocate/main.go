package main

import (
	"debug/elf"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

const storeDir = "/nix/store"

type tree struct {
	root string
}

func (t tree) store() string {
	return filepath.Join(t.root, storeDir)
}

func (t tree) inside(storeReference string) string {
	return filepath.Join(t.root, storeReference)
}

type loaderPaths struct {
	interpreter string
	runpath     []string
}

func isStoreReference(path string) bool {
	return strings.HasPrefix(path, storeDir+"/")
}

func main() {
	if len(os.Args) != 3 {
		fmt.Fprintln(os.Stderr, "usage: relocate-closure OUT STORE_PATHS")
		os.Exit(2)
	}
	if err := run(tree{root: os.Args[1]}, os.Args[2]); err != nil {
		fmt.Fprintln(os.Stderr, "relocate-closure:", err)
		os.Exit(1)
	}
}

func run(t tree, storePathsFile string) error {
	listing, err := os.ReadFile(storePathsFile)
	if err != nil {
		return err
	}
	paths := strings.Fields(string(listing))
	if len(paths) == 0 {
		return errors.New("the closure has no store paths")
	}
	if err := os.MkdirAll(t.store(), 0o755); err != nil {
		return err
	}
	for _, path := range paths {
		if !isStoreReference(path) {
			return fmt.Errorf("%s is not a store path", path)
		}
		if err := command("cp", "-a", "--no-preserve=links,ownership", path, t.store()); err != nil {
			return err
		}
	}
	if err := command("chmod", "-R", "u+w", t.store()); err != nil {
		return err
	}
	if err := filepath.WalkDir(t.store(), func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if err := relocate(t, path, entry); err != nil {
			return fmt.Errorf("relocating %s: %w", path, err)
		}
		return nil
	}); err != nil {
		return err
	}
	return filepath.WalkDir(t.store(), func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if err := verify(path, entry); err != nil {
			return fmt.Errorf("verifying %s: %w", path, err)
		}
		return nil
	})
}

func relocate(t tree, path string, entry fs.DirEntry) error {
	switch {
	case entry.Type()&fs.ModeSymlink != 0:
		return relocateSymlink(t, path)
	case entry.Type().IsRegular():
		return relocateElf(t, path)
	default:
		return nil
	}
}

func relocateSymlink(t tree, link string) error {
	target, err := os.Readlink(link)
	if err != nil || !isStoreReference(target) {
		return err
	}
	relative, err := filepath.Rel(filepath.Dir(link), t.inside(target))
	if err != nil {
		return err
	}
	if err := os.Remove(link); err != nil {
		return err
	}
	return os.Symlink(relative, link)
}

func relocateElf(t tree, path string) error {
	current, ok, err := readLoaderPaths(path)
	if err != nil || !ok {
		return err
	}
	origin := func(storeReference string) (string, error) {
		relative, err := filepath.Rel(filepath.Dir(path), t.inside(storeReference))
		if err != nil {
			return "", err
		}
		return "$ORIGIN/" + relative, nil
	}

	arguments := []string{}
	if isStoreReference(current.interpreter) {
		interpreter, err := origin(current.interpreter)
		if err != nil {
			return err
		}
		arguments = append(arguments, "--set-interpreter", interpreter)
	}
	if len(current.runpath) > 0 {
		runpath := []string{}
		for _, directory := range current.runpath {
			switch {
			case isStoreReference(directory):
				relative, err := origin(directory)
				if err != nil {
					return err
				}
				runpath = append(runpath, relative)
			case strings.HasPrefix(directory, "$ORIGIN"):
				runpath = append(runpath, directory)
			}
		}
		arguments = append(arguments, "--set-rpath", strings.Join(runpath, ":"))
	}
	if len(arguments) == 0 {
		return nil
	}
	return command("patchelf", append(arguments, path)...)
}

func isElf(handle *os.File) (bool, error) {
	magic := make([]byte, len(elf.ELFMAG))
	_, err := io.ReadFull(handle, magic)
	switch {
	case errors.Is(err, io.EOF), errors.Is(err, io.ErrUnexpectedEOF):
		return false, nil
	case err != nil:
		return false, err
	}
	return string(magic) == elf.ELFMAG, nil
}

func readLoaderPaths(path string) (loaderPaths, bool, error) {
	handle, err := os.Open(path)
	if err != nil {
		return loaderPaths{}, false, err
	}
	defer handle.Close()
	if ok, err := isElf(handle); err != nil || !ok {
		return loaderPaths{}, false, err
	}
	file, err := elf.NewFile(handle)
	if err != nil {
		return loaderPaths{}, false, err
	}
	if file.Type != elf.ET_EXEC && file.Type != elf.ET_DYN {
		return loaderPaths{}, false, nil
	}

	var paths loaderPaths
	for _, program := range file.Progs {
		if program.Type != elf.PT_INTERP {
			continue
		}
		contents := make([]byte, program.Filesz)
		if _, err := program.ReadAt(contents, 0); err != nil {
			return loaderPaths{}, false, err
		}
		paths.interpreter = strings.TrimRight(string(contents), "\x00")
	}
	dynamic := false
	for _, program := range file.Progs {
		dynamic = dynamic || program.Type == elf.PT_DYNAMIC
	}
	if dynamic && file.Section(".dynamic") == nil {
		return loaderPaths{}, false, errors.New("dynamic segment without a .dynamic section")
	}
	if dynamic {
		for _, tag := range []elf.DynTag{elf.DT_RUNPATH, elf.DT_RPATH} {
			values, err := file.DynString(tag)
			if err != nil {
				return loaderPaths{}, false, err
			}
			for _, value := range values {
				paths.runpath = append(paths.runpath, filepath.SplitList(value)...)
			}
		}
	}
	return paths, true, nil
}

func verify(path string, entry fs.DirEntry) error {
	switch {
	case entry.Type()&fs.ModeSymlink != 0:
		target, err := os.Readlink(path)
		if err != nil {
			return err
		}
		if isStoreReference(target) {
			return fmt.Errorf("still links to %s", target)
		}
	case entry.Type().IsRegular():
		paths, ok, err := readLoaderPaths(path)
		if err != nil || !ok {
			return err
		}
		if isStoreReference(paths.interpreter) {
			return fmt.Errorf("still loads %s", paths.interpreter)
		}
		for _, directory := range paths.runpath {
			if !strings.HasPrefix(directory, "$ORIGIN") {
				return fmt.Errorf("still searches %s", directory)
			}
		}
	}
	return nil
}

func command(name string, arguments ...string) error {
	cmd := exec.Command(name, arguments...)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("%s %s: %w", name, strings.Join(arguments, " "), err)
	}
	return nil
}
