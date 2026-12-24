//go:build !adminui

package adminui

import "io/fs"

func embeddedFS() fs.FS {
	return nil
}

// HasEmbedded reports whether the binary was compiled with -tags adminui and
// embedded admin UI assets.
func HasEmbedded() bool {
	return false
}
