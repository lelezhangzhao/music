package config

import (
	"fmt"
	"os"
	"path/filepath"

	"gopkg.in/yaml.v3"
)

type Config struct {
	ServerURL        string `yaml:"server_url"`
	AgentID          string `yaml:"agent_id"`
	AgentToken       string `yaml:"agent_token"`
	LibraryDir       string `yaml:"library_dir"`
	ExcelPath        string `yaml:"excel_path"`
	LocalListen      string `yaml:"local_listen"`
	DBPath           string `yaml:"db_path"`
	HeartbeatSec     int    `yaml:"heartbeat_sec"`
	ProbeIntervalSec int    `yaml:"probe_interval_sec"`
	// LyricsFetchIntervalMs is the minimum pacing between lrclib.net requests.
	LyricsFetchIntervalMs int `yaml:"lyrics_fetch_interval_ms"`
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
	if cfg.ServerURL == "" {
		cfg.ServerURL = "http://127.0.0.1:8080"
	}
	if cfg.LocalListen == "" {
		cfg.LocalListen = "127.0.0.1:8088"
	}
	if cfg.LibraryDir == "" {
		cfg.LibraryDir = "../downloads"
	}
	if cfg.DBPath == "" {
		cfg.DBPath = "./data/library.db"
	}
	if cfg.HeartbeatSec <= 0 {
		cfg.HeartbeatSec = 30
	}
	if cfg.ProbeIntervalSec <= 0 {
		cfg.ProbeIntervalSec = 300
	}
	if cfg.LyricsFetchIntervalMs <= 0 {
		cfg.LyricsFetchIntervalMs = 500
	}
	if cfg.AgentID == "" {
		return nil, fmt.Errorf("config: agent_id is required")
	}
	if cfg.AgentToken == "" {
		return nil, fmt.Errorf("config: agent_token is required")
	}
	base := filepath.Dir(path)
	resolve := func(p string) string {
		if p == "" || filepath.IsAbs(p) {
			return p
		}
		return filepath.Clean(filepath.Join(base, p))
	}
	cfg.LibraryDir = resolve(cfg.LibraryDir)
	cfg.DBPath = resolve(cfg.DBPath)
	if cfg.ExcelPath != "" {
		cfg.ExcelPath = resolve(cfg.ExcelPath)
	}
	return cfg, nil
}
