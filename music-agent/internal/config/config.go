package config

import (
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strings"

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

	// On-demand low-bitrate transcoding (relay bandwidth saving).
	TranscodeEnabled      *bool  `yaml:"transcode_enabled"`
	TranscodeDir          string `yaml:"transcode_dir"`
	TranscodeMaxBytes     int64  `yaml:"transcode_max_bytes"`
	TranscodeFormat       string `yaml:"transcode_format"`
	TranscodeBitrate      int    `yaml:"transcode_bitrate"`
	TranscodeConcurrency  int    `yaml:"transcode_concurrency"`
	TranscodeTimeoutSec   int    `yaml:"transcode_timeout_sec"`
	TranscodeThresholdBps int    `yaml:"transcode_threshold_bps"`
	FFmpegPath            string `yaml:"ffmpeg_path"`
}

// TranscodeIsEnabled returns the effective transcode switch (default enabled).
func (c *Config) TranscodeIsEnabled() bool {
	if c.TranscodeEnabled == nil {
		return true
	}
	return *c.TranscodeEnabled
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
	if cfg.TranscodeMaxBytes <= 0 {
		cfg.TranscodeMaxBytes = 20 * 1024 * 1024 * 1024
	}
	if cfg.TranscodeFormat == "" {
		cfg.TranscodeFormat = "mp3"
	}
	if cfg.TranscodeBitrate <= 0 {
		cfg.TranscodeBitrate = 128000
	}
	if cfg.TranscodeConcurrency <= 0 {
		cfg.TranscodeConcurrency = 2
	}
	if cfg.TranscodeTimeoutSec <= 0 {
		cfg.TranscodeTimeoutSec = 90
	}
	if cfg.TranscodeThresholdBps <= 0 {
		cfg.TranscodeThresholdBps = 192000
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
	defaultTranscodeDir := filepath.Join(filepath.Dir(cfg.DBPath), "transcode")
	if cfg.TranscodeDir == "" {
		cfg.TranscodeDir = defaultTranscodeDir
	} else {
		cfg.TranscodeDir = resolve(cfg.TranscodeDir)
	}
	if isSubdir(cfg.TranscodeDir, cfg.LibraryDir) {
		log.Printf("config: transcode_dir %q is inside library_dir %q, using default %q",
			cfg.TranscodeDir, cfg.LibraryDir, defaultTranscodeDir)
		cfg.TranscodeDir = defaultTranscodeDir
	}
	return cfg, nil
}

func isSubdir(dir, root string) bool {
	absDir, err1 := filepath.Abs(dir)
	absRoot, err2 := filepath.Abs(root)
	if err1 != nil || err2 != nil {
		return false
	}
	rel, err := filepath.Rel(absRoot, absDir)
	if err != nil {
		return false
	}
	return rel == "." || (rel != ".." && !strings.HasPrefix(rel, ".."+string(os.PathSeparator)))
}
