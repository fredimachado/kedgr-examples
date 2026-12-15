package version_test

import (
	"testing"

	"github.com/fredimachado/kedgr-examples/thumbs/app/internal/version"
)

func TestUnstampedVersionDefaults(t *testing.T) {
	if version.Version != "dev" || version.Commit != "unknown" {
		t.Fatalf("unstamped build = %s %s", version.Version, version.Commit)
	}
}
