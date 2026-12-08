package main

import "runtime/debug"

// version names the Soar module this binary was built with.
func version() string {
	info, ok := debug.ReadBuildInfo()
	if !ok {
		return "unknown"
	}
	for _, dep := range info.Deps {
		if dep.Path == "github.com/getlantern/soar" {
			return "soar " + dep.Version
		}
	}
	return "unknown"
}
