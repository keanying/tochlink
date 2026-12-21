//go:build !windows

package main

import (
	"os"
	"sharkode/peer"
)

func platformDesktop() desktop { return nil }

func readProfile() (*profile, error) { return nil, nil }
func deleteProfile() error           { return nil }
func saveProfile(profile) error      { return nil }

func runWakePolicy(ch <-chan string) {
	for range ch {
	}
}

func prepareDesktopWindow() (func(), error) { return nil, nil }
func prepareViewerWindow() (func(), error)  { return nil, nil }
func runViewerWindow(string) error          { return nil }
func runDesktopWindow(string) error         { return nil }
func showStartupError(error)                {}

func packagedForUpdates() bool { return false }

func autoStartEnabled() bool                                          { return false }
func setAutoStart(bool) error                                         { return os.ErrInvalid }
func openCurtain(key string, stop <-chan struct{}, exit func()) error { return os.ErrInvalid }

const stagingPrefix = ".sharkode-update-"

func startUpdate(string, []byte, string) error { return os.ErrInvalid }
func applyStagedUpdate() error                 { return os.ErrInvalid }

func lidPlan(string, int, int) (int, string) { return -1, "" }
func lidAC() bool                            { return false }

func (s *peerSession) systemAudio(_ *host, _ *peer.Link) {}
