package main

import (
	"encoding/json"
	"os"
	"path/filepath"
)

// The controller account is stored separately from the host account and is
// protected with DPAPI for the current Windows user, like account.dpapi.
func viewerFile() (string, error) {
	dir, e := os.UserConfigDir()
	if e != nil {
		return "", e
	}
	return filepath.Join(dir, "PulseLink", "viewer.dpapi"), nil
}

func readViewerAccount() (viewerAccount, error) {
	var a viewerAccount
	file, e := viewerFile()
	if e != nil {
		return a, e
	}
	b, e := os.ReadFile(file)
	if os.IsNotExist(e) {
		return a, nil
	}
	if e != nil {
		return a, e
	}
	if b, e = protect(b, false); e != nil {
		return a, e
	}
	e = json.Unmarshal(b, &a)
	return a, e
}

func saveViewerAccount(a viewerAccount) error {
	path, e := viewerFile()
	if e != nil {
		return e
	}
	if !a.signedIn() {
		e = os.Remove(path)
		if os.IsNotExist(e) {
			return nil
		}
		return e
	}
	b, e := json.Marshal(a)
	if e != nil {
		return e
	}
	if b, e = protect(b, true); e != nil {
		return e
	}
	dir := filepath.Dir(path)
	if e = os.MkdirAll(dir, 0700); e != nil {
		return e
	}
	f, e := os.CreateTemp(dir, "viewer-*")
	if e != nil {
		return e
	}
	defer os.Remove(f.Name())
	if _, e = f.Write(b); e != nil {
		f.Close()
		return e
	}
	if e = f.Close(); e != nil {
		return e
	}
	return os.Rename(f.Name(), path)
}
