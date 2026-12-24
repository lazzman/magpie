package update

import (
	"os"
	"strings"

	"github.com/yetone/magpie/internal/settings"
)

// Source is Settings' effective update source: automatic uses the personal
// GitHub Release mirror, as settings.UpdateSourceGitHub does. A custom
// feed keeps automatic file routing as before. The explicit
// settings.UpdateSourceSite choice keeps the site's original behavior.
// Every release still goes through Release.verify with the original
// Ed25519 key, version and signed checksums. MAGPIE_UPDATE_FEED, a test's
// feed, is never overridden by it.
func Source() string {
	switch source := settings.Shared().UpdateSource; source {
	case settings.UpdateSourceSite, settings.UpdateSourceGitHub:
		return source
	}
	if os.Getenv("MAGPIE_UPDATE_FEED") != "" {
		return ""
	}
	return settings.UpdateSourceGitHub
}

func personalAsset(asset Asset) Asset {
	if Source() != settings.UpdateSourceGitHub {
		return asset
	}
	prefix := githubWeb + "/" + attestRepo + "/releases/download/"
	for _, address := range []*string{&asset.URL, &asset.GitHub} {
		if rest, ok := strings.CutPrefix(*address, prefix); ok {
			*address = githubWeb + "/" + releaseRepo + "/releases/download/" + rest
			asset.API = ""
		}
	}
	return asset
}
