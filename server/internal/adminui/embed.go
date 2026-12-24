//go:build adminui

package adminui

import (
	"embed"
	"io/fs"
)

//go:embed all:dist
var embeddedAssets embed.FS

func embeddedFS() fs.FS {
	sub, err := fs.Sub(embeddedAssets, "dist")
	if err != nil {
		return nil
	}
	return sub
}

// HasEmbedded reports whether the binary was compiled with -tags adminui and
// embedded admin UI assets.
func HasEmbedded() bool {
	return embeddedFS() != nil
}
