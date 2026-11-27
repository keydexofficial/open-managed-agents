package devinit

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"time"

	"go.yaml.in/yaml/v3"
)

const (
	specVersion            = 1
	workspaceCount         = 2
	apiKeysPerWorkspace    = 2
	maxModelProviderCount  = 100
	maxModelIDsPerProvider = 100
)

// Spec is the strict dev-init.yaml contract.
type Spec struct {
	LocalE2BAPIURL   string
	LocalOpenObserve bool
	Version          int
	FixedSecretsDir  string
	OrganizationName string
	UserEmail        string
	UserName         string
	UserRole         string
	Workspaces       []WorkspaceSpec
}

type WorkspaceSpec struct {
	Ref       string
	Name      string
	IsDefault bool
	APIKeys   []APIKeySpec
}

type APIKeySpec struct {
	Ref  string
	Name string
}

// loadStrictYAML decodes one YAML document into target while rejecting unknown
// fields, null values and multiple documents, matching the runtime config
// boundary behavior.
func loadStrictYAML(path string, target any) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return fmt.Errorf("read %s: %w", path, err)
	}
	var document yaml.Node
	decoder := yaml.NewDecoder(bytes.NewReader(data))
	if err := decoder.Decode(&document); errors.Is(err, io.EOF) {
		return fmt.Errorf("%s must be a YAML mapping", path)
	} else if err != nil {
		return fmt.Errorf("parse %s: %w", path, err)
	}
	if len(document.Content) == 0 {
		return fmt.Errorf("%s must be a YAML mapping", path)
	}
	var extra yaml.Node
	if err := decoder.Decode(&extra); !errors.Is(err, io.EOF) {
		if err != nil {
			return fmt.Errorf("parse %s: %w", path, err)
		}
		return fmt.Errorf("%s: multiple YAML documents are not supported", path)
	}
	root := document.Content[0]
	if root.Kind != yaml.MappingNode {
		return fmt.Errorf("%s must be a YAML mapping", path)
	}
	if err := rejectUnknownYAMLFields(root, reflect.TypeOf(target).Elem(), path); err != nil {
		return err
	}
	if err := root.Decode(target); err != nil {
		return fmt.Errorf("decode %s: %w", path, err)
	}
	return nil
}

func rejectUnknownYAMLFields(node *yaml.Node, structType reflect.Type, path string) error {
	if node.Kind != yaml.MappingNode {
		return fmt.Errorf("%s must be a YAML mapping", path)
	}
	known := map[string]reflect.Type{}
	for i := 0; i < structType.NumField(); i++ {
		field := structType.Field(i)
		if field.PkgPath != "" {
			continue
		}
		name := strings.Split(field.Tag.Get("yaml"), ",")[0]
		if name == "" {
			name = field.Name
		}
		known[name] = field.Type
	}
	for i := 0; i+1 < len(node.Content); i += 2 {
		key := node.Content[i].Value
		fieldType, ok := known[key]
		if !ok {
			return fmt.Errorf("%s: field %q not found in %s", path, key, structType.Name())
		}
		value := node.Content[i+1]
		if value.Tag == "!!null" {
			return fmt.Errorf("%s: %s must not be null", path, key)
		}
		if err := rejectUnknownNestedYAMLFields(value, fieldType, path, key); err != nil {
			return err
		}
	}
	return nil
}

func rejectUnknownNestedYAMLFields(node *yaml.Node, fieldType reflect.Type, path, prefix string) error {
	for fieldType.Kind() == reflect.Pointer {
		fieldType = fieldType.Elem()
	}
	switch fieldType.Kind() {
	case reflect.Struct:
		if fieldType == reflect.TypeOf(time.Duration(0)) {
			return nil
		}
		if node.Kind != yaml.MappingNode {
			return fmt.Errorf("%s: %s must be a mapping", path, prefix)
		}
		for i := 0; i+1 < len(node.Content); i += 2 {
			key := node.Content[i].Value
			known := false
			var nested reflect.Type
			for j := 0; j < fieldType.NumField(); j++ {
				field := fieldType.Field(j)
				if field.PkgPath != "" {
					continue
				}
				name := strings.Split(field.Tag.Get("yaml"), ",")[0]
				if name == "" {
					name = field.Name
				}
				if name == key {
					known = true
					nested = field.Type
					break
				}
			}
			if !known {
				return fmt.Errorf("%s: field %q not found under %s", path, key, prefix)
			}
			value := node.Content[i+1]
			if value.Tag == "!!null" {
				return fmt.Errorf("%s: %s.%s must not be null", path, prefix, key)
			}
			if err := rejectUnknownNestedYAMLFields(value, nested, path, prefix+"."+key); err != nil {
				return err
			}
		}
	case reflect.Slice:
		if node.Kind != yaml.SequenceNode {
			return fmt.Errorf("%s: %s must be a sequence", path, prefix)
		}
		element := fieldType.Elem()
		for _, item := range node.Content {
			if err := rejectUnknownNestedYAMLFields(item, element, path, prefix+"[]"); err != nil {
				return err
			}
		}
	}
	return nil
}

type rawSpec struct {
	LocalE2BAPIURL   string `yaml:"local_e2b_api_url"`
	LocalOpenObserve bool   `yaml:"local_openobserve"`
	Version          int    `yaml:"version"`
	FixedSecretsDir  string `yaml:"fixed_secrets_dir"`
	Organization     struct {
		Name string `yaml:"name"`
	} `yaml:"organization"`
	User struct {
		Email string `yaml:"email"`
		Name  string `yaml:"name"`
		Role  string `yaml:"role"`
	} `yaml:"user"`
	Workspaces []struct {
		Ref       string `yaml:"ref"`
		Name      string `yaml:"name"`
		IsDefault bool   `yaml:"is_default"`
		APIKeys   []struct {
			Ref  string `yaml:"ref"`
			Name string `yaml:"name"`
		} `yaml:"api_keys"`
	} `yaml:"workspaces"`
}

func LoadSpec(path string) (Spec, error) {
	path, err := filepath.Abs(path)
	if err != nil {
		return Spec{}, err
	}
	var raw rawSpec
	if err := loadStrictYAML(path, &raw); err != nil {
		return Spec{}, err
	}
	spec := Spec{
		LocalE2BAPIURL:   strings.TrimSpace(raw.LocalE2BAPIURL),
		LocalOpenObserve: raw.LocalOpenObserve,
		Version:          raw.Version,
		FixedSecretsDir:  raw.FixedSecretsDir,
		OrganizationName: raw.Organization.Name,
		UserEmail:        raw.User.Email,
		UserName:         raw.User.Name,
		UserRole:         raw.User.Role,
	}
	for _, workspace := range raw.Workspaces {
		keys := make([]APIKeySpec, 0, len(workspace.APIKeys))
		for _, key := range workspace.APIKeys {
			keys = append(keys, APIKeySpec{Ref: key.Ref, Name: key.Name})
		}
		spec.Workspaces = append(spec.Workspaces, WorkspaceSpec{
			Ref:       workspace.Ref,
			Name:      workspace.Name,
			IsDefault: workspace.IsDefault,
			APIKeys:   keys,
		})
	}
	if err := spec.validate(); err != nil {
		return Spec{}, fmt.Errorf("%s: %w", path, err)
	}
	if !filepath.IsAbs(spec.FixedSecretsDir) {
		spec.FixedSecretsDir = filepath.Join(filepath.Dir(path), spec.FixedSecretsDir)
	}
	return spec, nil
}

func (s Spec) validate() error {
	if s.Version != specVersion {
		return fmt.Errorf("version must be %d", specVersion)
	}
	if s.LocalE2BAPIURL != "" {
		endpoint, err := url.Parse(s.LocalE2BAPIURL)
		if err != nil || endpoint.Hostname() == "" || (endpoint.Scheme != "http" && endpoint.Scheme != "https") || endpoint.User != nil || endpoint.RawQuery != "" || endpoint.Fragment != "" {
			return errors.New("local_e2b_api_url 必须是不含凭据、查询参数或片段的 HTTP(S) 完整地址")
		}
	}
	if strings.TrimSpace(s.FixedSecretsDir) == "" {
		return errors.New("fixed_secrets_dir is required")
	}
	if strings.TrimSpace(s.OrganizationName) == "" {
		return errors.New("organization.name is required")
	}
	if err := validateEmail(s.UserEmail); err != nil {
		return fmt.Errorf("user.email: %w", err)
	}
	if strings.TrimSpace(s.UserName) == "" {
		return errors.New("user.name is required")
	}
	if s.UserRole != "admin" {
		return errors.New("user.role must be \"admin\"")
	}
	if len(s.Workspaces) != workspaceCount {
		return fmt.Errorf("workspaces must contain exactly %d entries", workspaceCount)
	}
	refs := map[string]bool{}
	names := map[string]bool{}
	defaults := 0
	for _, workspace := range s.Workspaces {
		if strings.TrimSpace(workspace.Ref) == "" {
			return errors.New("workspace ref is required")
		}
		if refs[workspace.Ref] {
			return fmt.Errorf("workspace ref %q is duplicated", workspace.Ref)
		}
		refs[workspace.Ref] = true
		if strings.TrimSpace(workspace.Name) == "" {
			return fmt.Errorf("workspace %q: name is required", workspace.Ref)
		}
		if names[workspace.Name] {
			return fmt.Errorf("workspace name %q is duplicated", workspace.Name)
		}
		names[workspace.Name] = true
		if workspace.IsDefault {
			defaults++
		}
		if len(workspace.APIKeys) != apiKeysPerWorkspace {
			return fmt.Errorf("workspace %q: api_keys must contain exactly %d entries", workspace.Ref, apiKeysPerWorkspace)
		}
		keyRefs := map[string]bool{}
		for _, key := range workspace.APIKeys {
			if strings.TrimSpace(key.Ref) == "" {
				return fmt.Errorf("workspace %q: api key ref is required", workspace.Ref)
			}
			if keyRefs[key.Ref] {
				return fmt.Errorf("workspace %q: api key ref %q is duplicated", workspace.Ref, key.Ref)
			}
			keyRefs[key.Ref] = true
			if strings.TrimSpace(key.Name) == "" {
				return fmt.Errorf("workspace %q: api key %q: name is required", workspace.Ref, key.Ref)
			}
		}
	}
	if defaults != 1 {
		return fmt.Errorf("workspaces must declare exactly one default workspace")
	}
	return nil
}

func validateEmail(email string) error {
	if strings.TrimSpace(email) == "" || !strings.Contains(email, "@") {
		return errors.New("must be a valid email address")
	}
	local, domain, found := strings.Cut(email, "@")
	if local == "" || domain == "" || !found || strings.Contains(domain, "..") || !strings.Contains(domain, ".") {
		return errors.New("must be a valid email address")
	}
	return nil
}
