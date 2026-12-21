//go:build !windows

package main

// Off Windows the controller keeps its account in memory only.
func readViewerAccount() (viewerAccount, error) { return viewerAccount{}, nil }
func saveViewerAccount(viewerAccount) error     { return nil }
