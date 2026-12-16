package turn

import (
	"crypto/hmac"
	"crypto/sha1"
	"encoding/base64"
	"fmt"
	"time"

	"music-server/internal/config"
)

type ICEServer struct {
	URLs       []string `json:"urls"`
	Username   string   `json:"username,omitempty"`
	Credential string   `json:"credential,omitempty"`
}

// Credentials returns the time-limited TURN REST username/credential pair.
func Credentials(sharedSecret, identity string, ttl time.Duration) (string, string) {
	exp := time.Now().Add(ttl).Unix()
	username := fmt.Sprintf("%d:%s", exp, identity)
	mac := hmac.New(sha1.New, []byte(sharedSecret))
	mac.Write([]byte(username))
	credential := base64.StdEncoding.EncodeToString(mac.Sum(nil))
	return username, credential
}

// IceServers builds the ICE server list handed to both agent and app.
func IceServers(cfg config.TURNConfig, identity string) []ICEServer {
	if !cfg.Enabled || cfg.Host == "" {
		return nil
	}
	out := []ICEServer{{
		URLs: []string{fmt.Sprintf("stun:%s:%d", cfg.Host, cfg.Port)},
	}}
	if cfg.SharedSecret == "" {
		return out
	}
	ttl := time.Duration(cfg.CredentialTTLSec) * time.Second
	if ttl <= 0 {
		ttl = time.Hour
	}
	username, credential := Credentials(cfg.SharedSecret, identity, ttl)
	urls := []string{
		fmt.Sprintf("turn:%s:%d?transport=udp", cfg.Host, cfg.Port),
		fmt.Sprintf("turn:%s:%d?transport=tcp", cfg.Host, cfg.Port),
	}
	if cfg.TLSPort > 0 {
		urls = append(urls, fmt.Sprintf("turns:%s:%d?transport=tcp", cfg.Host, cfg.TLSPort))
	}
	out = append(out, ICEServer{
		URLs:       urls,
		Username:   username,
		Credential: credential,
	})
	return out
}
