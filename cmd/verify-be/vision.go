package main

import (
	"errors"
	"fmt"
	"os"
	"strings"

	"go.yaml.in/yaml/v3"
)

func configuredVisionModel() (string, error) {
	return configuredRealModel("VERIFY_BE_VISION_PROVIDERS", "VERIFY_BE_VISION_MODEL")
}

type verifyModelProvidersFile struct {
	Version   int `yaml:"version"`
	Providers []struct {
		ModelIDs []string `yaml:"model_ids"`
	} `yaml:"providers"`
}

func configuredRealModel(providersVariable, modelVariable string) (string, error) {
	path := strings.TrimSpace(os.Getenv(providersVariable))
	model := strings.TrimSpace(os.Getenv(modelVariable))
	data, err := os.ReadFile(path)
	if err != nil {
		return "", errors.New("model verification requires an explicit valid providers file")
	}
	var providers verifyModelProvidersFile
	if err := yaml.Unmarshal(data, &providers); err != nil || providers.Version != 1 || len(providers.Providers) == 0 {
		return "", errors.New("model verification requires an explicit valid providers file")
	}
	matches := 0
	for _, provider := range providers.Providers {
		for _, candidate := range provider.ModelIDs {
			if strings.TrimSpace(candidate) == model {
				matches++
			}
		}
	}
	if model == "" || matches != 1 {
		return "", fmt.Errorf("configured model must identify a model in exactly one configured provider")
	}
	return model, nil
}
