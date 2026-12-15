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

	cmd := "cd ~/x && git worktree add ../x-y -b ced-2715-runs-on origin/main && python3 - <<'EOF'\nprint('CED-2654')\nEOF\n" +
		"gh pr view 1014 -R cedana/cedana && gh pr merge 12 -R cedana/.github-private --squash; gh pr create --title \"CED-2711: docs\""
	refs, creates := actedOn(cmd)
	if want := []string{"ticket:CED-2715", "pull:cedana/.github-private#12", "ticket:CED-2711"}; !slices.Equal(refs, want) || !creates {
		t.Errorf("actedOn: got %v %v\nwant %v true", refs, creates, want)
	}

	cmd = "cd ~/x && git commit -q -m \"$(cat <<'EOF'\nCED-2654: Apptainer\n\nWith cedana#1014\nEOF\n)\" && cat <<EOF > notes\nCED-1\nEOF"
	if refs, _ := actedOn(cmd); !slices.Equal(refs, []string{"ticket:CED-2654", "ref:cedana#1014"}) {
		t.Errorf("heredoc: got %v", refs)
	}

	cmd = "cat > t.go <<'EOF'\ngit commit -m \"CED-9\" && gh pr create --title CED-8\nEOF\npython3 - <<EOF\nprint('CED-7')\nEOF"
	if refs, creates := actedOn(cmd); len(refs) > 0 || creates {
		t.Errorf("a file's or script's heredoc counted: %v %v", refs, creates)
	}
	cmd = "zsh -ic 'curl -s https://api.linear.app/graphql -d \"{ issue(id: \\\"CED-2382\\\") { title } }\"'"
	if refs, _ := actedOn(cmd); !slices.Equal(refs, []string{"ticket:CED-2382"}) {
		t.Errorf("linear api: got %v", refs)
	}
}
