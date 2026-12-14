package main

import (
	"slices"
	"testing"
)

func TestFindRefs(t *testing.T) {
	got := findRefs("Fixed in cedana#1014 and cedana/cedana-gpu#371 (PR #12), see https://github.com/cedana/cedana/pull/9/files, "+
		"https://linear.app/cedana/issue/ced-2654/slug and https://marshal.cedana.ai/integrations/CED-2654; CED-2715 uses UTF-8.", false)
	want := []string{"pull:cedana/cedana#9", "ticket:CED-2654", "marshal:CED-2654", "ticket:CED-2715", "ticket:UTF-8",
		"ref:cedana#1014", "ref:cedana/cedana-gpu#371", "pr:12"}
	if !slices.Equal(got, want) {
		t.Errorf("got %v\nwant %v", got, want)
	}
	if got := findRefs("Created https://github.com/o/r/pull/3 for CED-1", true); !slices.Equal(got, []string{"pull:o/r#3"}) {
		t.Errorf("command output: got %v", got)
	}
}
