package devinit

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const validSpec = `
version: 1
fixed_secrets_dir: /tmp/fixed-secrets
organization:
  name: OMA Local
user:
  email: test@oma.ai
  name: Local Test
  role: admin
workspaces:
  - ref: default
    name: default
    is_default: true
    api_keys:
      - ref: key-1
        name: default-key-1
      - ref: key-2
        name: default-key-2
  - ref: secondary
    name: secondary
    is_default: false
    api_keys:
      - ref: key-1
        name: secondary-key-1
      - ref: key-2
        name: secondary-key-2
`

func writeSpecFile(t *testing.T, content string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "dev-init.yaml")
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestLoadSpecRejectsMalformedInputs(t *testing.T) {
	cases := map[string]string{
		"unknown field":        strings.Replace(validSpec, "organization:", "mystery: 1\norganization:", 1),
		"multiple documents":   validSpec + "\n---\nversion: 1\n",
		"null value":           strings.Replace(validSpec, "name: OMA Local", "name:", 1),
		"wrong version":        strings.Replace(validSpec, "version: 1", "version: 2", 1),
		"invalid email":        strings.Replace(validSpec, "test@oma.ai", "not-an-email", 1),
		"non admin role":       strings.Replace(validSpec, "role: admin", "role: developer", 1),
		"one workspace":        strings.Replace(validSpec, "  - ref: secondary\n    name: secondary\n    is_default: false\n    api_keys:\n      - ref: key-1\n        name: secondary-key-1\n      - ref: key-2\n        name: secondary-key-2\n", "", 1),
		"duplicate ws ref":     strings.Replace(validSpec, "ref: secondary", "ref: default", 1),
		"no default workspace": strings.Replace(validSpec, "is_default: true", "is_default: false", 1),
		"three key refs":       strings.Replace(validSpec, "      - ref: key-2\n        name: default-key-2\n", "      - ref: key-2\n        name: default-key-2\n      - ref: key-3\n        name: default-key-3\n", 1),
		"duplicate key ref":    strings.Replace(validSpec, "      - ref: key-2\n        name: default-key-2\n", "      - ref: key-1\n        name: default-key-2\n", 1),
	}
	for name, content := range cases {
		t.Run(name, func(t *testing.T) {
			if _, err := LoadSpec(writeSpecFile(t, content)); err == nil {
				t.Fatalf("LoadSpec() error = nil for %s, want failure", name)
			}
		})
	}
}

func TestLoadSpecResolvesRelativeProviderFile(t *testing.T) {
	path := writeSpecFile(t, strings.Replace(validSpec, "/tmp/fixed-secrets", "./secrets", 1))
	spec, err := LoadSpec(path)
	if err != nil {
		t.Fatal(err)
	}
	if spec.Version != 1 {
		t.Fatalf("Version = %d, want 1", spec.Version)
	}
	if spec.FixedSecretsDir != filepath.Join(filepath.Dir(path), "secrets") {
		t.Fatalf("FixedSecretsDir = %q, want secrets beside the init file", spec.FixedSecretsDir)
	}
	if len(spec.Workspaces) != 2 || len(spec.Workspaces[0].APIKeys) != 2 {
		t.Fatalf("unexpected workspaces: %+v", spec.Workspaces)
	}
}

func TestLoadSpecAcceptsLocalE2BAPIURL(t *testing.T) {
	if _, err := LoadSpec(writeSpecFile(t, validSpec+"\nlocal_e2b_api_url: http://127.0.0.1:43268\n")); err != nil {
		t.Fatalf("独立本地提供方地址应被接受: %v", err)
	}
}

func TestLoadSpecRejectsInvalidLocalE2BAPIURL(t *testing.T) {
	for _, endpoint := range []string{"not-a-url", "/relative", "ftp://localhost:43268", "http://user:password@localhost:43268", "http://localhost:43268?query=1", "http://localhost:43268#fragment"} {
		if _, err := LoadSpec(writeSpecFile(t, validSpec+"\nlocal_e2b_api_url: "+endpoint+"\n")); err == nil {
			t.Fatalf("非法本地提供方地址应在入口被拒绝: %s", endpoint)
		}
	}
}
