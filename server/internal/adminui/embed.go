//go:build adminui

package adminui

import (
	"embed"
	"io/fs"
)

//go:embed dist
var embeddedDist embed.FS

// Embedded reports whether compiled admin UI assets are embedded in this binary.
func Embedded() bool {
	return true
}

func embeddedFS() fs.FS {
	sub, err := fs.Sub(embeddedDist, "dist")
	if err != nil {
		return nil
	}
	return sub
}
