package main

import (
	"path/filepath"
	"slices"
	"testing"
)

func TestUnlink(t *testing.T) {
	unlinked.file, unlinked.m = filepath.Join(t.TempDir(), "unlinked.json"), nil
	for _, l := range []string{"https://github.com/o/r/pull/3/files", "https://linear.app/x/issue/ced-1/slug"} {
		if err := unlink("s", l); err != nil {
			t.Fatal(err)
		}
	}
	unlinked.m = nil // as after a restart
	got := without([]string{"https://linear.app/x/issue/CED-1", "https://marshal.cedana.ai/integrations/CED-1",
		"https://github.com/o/r/pull/3", "https://github.com/o/r/pull/30"}, removedLinks("s"))
	want := []string{"https://marshal.cedana.ai/integrations/CED-1", "https://github.com/o/r/pull/30"}
	if !slices.Equal(got, want) {
		t.Errorf("got %v\nwant %v", got, want)
	}
}
