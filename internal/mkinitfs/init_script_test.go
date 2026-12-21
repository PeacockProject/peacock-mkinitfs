package mkinitfs

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The root can live in a nested GPT container whose outer partition has no
// stable name. Guard against reintroducing the old jflte/userdata lookup.
func TestRootDiscoveryHasNoPartitionNameAssumptions(t *testing.T) {
	initPath := filepath.Join(t.TempDir(), "init.sh")
	if err := GenerateInitScript(initPath, InitConfig{
		RootLabel:  "ROOT",
		InitSystem: "openrc",
	}); err != nil {
		t.Fatalf("GenerateInitScript: %v", err)
	}
	initBody, err := os.ReadFile(initPath)
	if err != nil {
		t.Fatalf("read generated init: %v", err)
	}
	helperBody, _, err := loadAsset(InitConfig{}, "subparts-mount.sh")
	if err != nil {
		t.Fatalf("load subparts-mount.sh: %v", err)
	}

	forbiddenInit := []string{
		"resize2fs",
		"add_container_candidates",
		"refresh_nested_candidates",
		"bootlog_try_label_or_fallback",
		"PRP_ROOTFS",
		`by-name/userdata`,
	}
	for _, needle := range forbiddenInit {
		if strings.Contains(string(initBody), needle) {
			t.Errorf("generated init still contains %q", needle)
		}
	}
	forbiddenHelper := []string{
		"USERDATA_DEV_HINT",
		"resolve_userdata_dev",
		"find_best_gpt_container_dev",
		`by-name/userdata`,
	}
	for _, needle := range forbiddenHelper {
		if strings.Contains(string(helperBody), needle) {
			t.Errorf("subparts helper still contains %q", needle)
		}
	}

	for _, needle := range []string{"/usr/lib/peacock/subparts-mount.sh", `find_root_partition "ROOT"`} {
		if !strings.Contains(string(initBody), needle) {
			t.Errorf("generated init does not use generic discovery: missing %q", needle)
		}
	}
	for _, needle := range []string{"gpt_signature", "losetup -P", "find_root_partition"} {
		if !strings.Contains(string(helperBody), needle) {
			t.Errorf("subparts helper does not implement generic discovery: missing %q", needle)
		}
	}
}

// BusyBox switch_root checks getpid()==1 and prints usage when run as a child.
// The shell is PID 1, so every handoff must exec it rather than fork it.
func TestSwitchRootHandoffUsesExec(t *testing.T) {
	for _, initSystem := range []string{"openrc", "systemd"} {
		t.Run(initSystem, func(t *testing.T) {
			initPath := filepath.Join(t.TempDir(), "init.sh")
			if err := GenerateInitScript(initPath, InitConfig{
				RootLabel:  "ROOT",
				InitSystem: initSystem,
			}); err != nil {
				t.Fatalf("GenerateInitScript: %v", err)
			}
			initBody, err := os.ReadFile(initPath)
			if err != nil {
				t.Fatalf("read generated init: %v", err)
			}
			if !strings.Contains(string(initBody), "exec /bin/busybox switch_root") {
				t.Fatal("generated init does not exec switch_root")
			}
			for _, line := range strings.Split(string(initBody), "\n") {
				trimmed := strings.TrimSpace(line)
				if strings.HasPrefix(trimmed, "/bin/busybox switch_root") {
					t.Errorf("generated init runs switch_root as a child: %q", trimmed)
				}
			}
		})
	}
}
