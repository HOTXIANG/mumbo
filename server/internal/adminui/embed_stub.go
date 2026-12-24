//go:build !adminui

package adminui

import "io/fs"

// Embedded reports whether compiled admin UI assets are embedded in this binary.
func Embedded() bool {
	return false
}

func embeddedFS() fs.FS {
	return nil
}
