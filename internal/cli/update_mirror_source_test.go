package cli

import (
	"strings"
	"testing"

	"github.com/yetone/magpie/internal/settings"
)

// magpie update mirror says where updates come from as Settings' update
// source has it: on GitHub only it never names usemagpie.ai (coldin04 on
// X), on usemagpie.ai only it says no mirror is used.
func TestUpdateMirrorSaysTheSource(t *testing.T) {
	groupsHome(t)
	t.Setenv("MAGPIE_UPDATE_FEED", "")
	for _, c := range []struct {
		source, mirror string
		want, never    string
	}{
		{"", "", "from GitHub alone", "usemagpie.ai"},
		{"", "https://mirror.example/", "through https://mirror.example/", "usemagpie.ai"},
		{settings.UpdateSourceGitHub, "", "from GitHub alone", "usemagpie.ai"},
		{settings.UpdateSourceGitHub, "https://mirror.example/", "through https://mirror.example/", "usemagpie.ai"},
		{settings.UpdateSourceSite, "https://mirror.example/", "no mirror is used", "mirror.example"},
	} {
		s := settings.Load()
		s.UpdateSource, s.UpdateMirror = c.source, c.mirror
		if err := settings.Save(s); err != nil {
			t.Fatal(err)
		}
		out, err := stdoutOf(t, func() error { return updateCmd([]string{"update", "mirror"}) })
		if err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(out, c.want) || strings.Contains(out, c.never) {
			t.Errorf("source %q mirror %q: %q", c.source, c.mirror, out)
		}
	}
}

func TestUpdateMirrorSaysCustomFeed(test *testing.T) {
	groupsHome(test)
	test.Setenv("MAGPIE_UPDATE_FEED", "http://custom.invalid/api/latest")
	if err := settings.Save(settings.Settings{}); err != nil {
		test.Fatal(err)
	}
	output, err := stdoutOf(test, func() error { return updateCmd([]string{"update", "mirror"}) })
	if err != nil || !strings.Contains(output, "custom update feed") || strings.Contains(output, "usemagpie.ai") {
		test.Fatalf("custom source: %q: %v", output, err)
	}
}
