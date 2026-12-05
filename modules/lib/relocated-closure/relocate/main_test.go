package main

import (
	"debug/elf"
	"os"
	"path/filepath"
	"testing"
)

func TestIsElfReadsOnlyTheMagic(t *testing.T) {
	cases := map[string]struct {
		contents []byte
		elf      bool
	}{
		"empty":     {contents: nil, elf: false},
		"shorter":   {contents: []byte("\x7fEL"), elf: false},
		"text":      {contents: []byte("import os\n"), elf: false},
		"elf magic": {contents: []byte(elf.ELFMAG + "\x02\x01\x01"), elf: true},
	}
	directory := t.TempDir()
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			path := filepath.Join(directory, name)
			if err := os.WriteFile(path, c.contents, 0o644); err != nil {
				t.Fatal(err)
			}
			handle, err := os.Open(path)
			if err != nil {
				t.Fatal(err)
			}
			defer handle.Close()
			got, err := isElf(handle)
			if err != nil {
				t.Fatal(err)
			}
			if got != c.elf {
				t.Fatalf("isElf = %v, want %v", got, c.elf)
			}
		})
	}
}
