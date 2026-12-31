package config

import (
	"fmt"
	"os"

	"gopkg.in/yaml.v3"
)

type AgentConfig struct {
	ID    string `yaml:"id"`
	Token string `yaml:"token"`
}

type UserConfig struct {
	Username string `yaml:"username"`
	Password string `yaml:"password"`
}

type TURNConfig struct {
	Enabled          bool   `yaml:"enabled"`
	Host             string `yaml:"host"`
	Port             int    `yaml:"port"`
	TLSPort          int    `yaml:"tls_port"`
	SharedSecret     string `yaml:"shared_secret"`
	CredentialTTLSec int    `yaml:"credential_ttl_sec"`
}

type TiangongConfig struct {
	OwnerUsername string `yaml:"owner_username"`
	WorkerToken   string `yaml:"worker_token"`
	APKDir        string `yaml:"apk_dir"`
}

type Config struct {
	Listen        string         `yaml:"listen"`
	TLSCert       string         `yaml:"tls_cert"`
	TLSKey        string         `yaml:"tls_key"`
	JWTSecret     string         `yaml:"jwt_secret"`
	DBPath        string         `yaml:"db_path"`
	AppReleaseDir string         `yaml:"app_release_dir"`
	TokenTTLSec   int            `yaml:"token_ttl_sec"`
	SessionTTLSec int            `yaml:"session_ttl_sec"`
	Agents        []AgentConfig  `yaml:"agents"`
	Users         []UserConfig   `yaml:"users"`
	TURN          TURNConfig     `yaml:"turn"`
	Tiangong      TiangongConfig `yaml:"tiangong"`
}

func Load(path string) (*Config, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	cfg := &Config{}
	if err := yaml.Unmarshal(raw, cfg); err != nil {
		return nil, fmt.Errorf("parse config: %w", err)
	}
	if cfg.Listen == "" {
		cfg.Listen = ":8080"
	}
	if cfg.DBPath == "" {
		cfg.DBPath = "./data/catalog.db"
	}
	if cfg.TokenTTLSec <= 0 {
		cfg.TokenTTLSec = 7 * 24 * 3600
	}
	if cfg.SessionTTLSec <= 0 {
		cfg.SessionTTLSec = 600
	}
	if cfg.TURN.Port == 0 {
		cfg.TURN.Port = 3478
	}
	if cfg.TURN.CredentialTTLSec <= 0 {
		cfg.TURN.CredentialTTLSec = 3600
	}
	if len(cfg.Agents) == 0 {
		return nil, fmt.Errorf("config: at least one agent is required")
	}
	if len(cfg.Users) == 0 {
		return nil, fmt.Errorf("config: at least one user is required")
	}
	if cfg.JWTSecret == "" {
		return nil, fmt.Errorf("config: jwt_secret is required")
	}
	return cfg, nil
}
