package auth

import (
	"crypto/hmac"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"
)

type payload struct {
	Sub string `json:"sub"`
	Iat int64  `json:"iat"`
	Exp int64  `json:"exp"`
}

type TokenManager struct {
	secret []byte
}

func NewTokenManager(secret string) *TokenManager {
	return &TokenManager{secret: []byte(secret)}
}

func (m *TokenManager) Issue(subject string, ttl time.Duration) (string, int64, error) {
	now := time.Now()
	p := payload{Sub: subject, Iat: now.Unix(), Exp: now.Add(ttl).Unix()}
	raw, err := json.Marshal(p)
	if err != nil {
		return "", 0, err
	}
	body := base64.RawURLEncoding.EncodeToString(raw)
	sig := m.sign(body)
	return body + "." + sig, p.Exp, nil
}

func (m *TokenManager) Verify(token string) (string, error) {
	parts := strings.Split(token, ".")
	if len(parts) != 2 {
		return "", errors.New("bad token format")
	}
	expected := m.sign(parts[0])
	if subtle.ConstantTimeCompare([]byte(expected), []byte(parts[1])) != 1 {
		return "", errors.New("bad token signature")
	}
	raw, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		return "", errors.New("bad token payload")
	}
	var p payload
	if err := json.Unmarshal(raw, &p); err != nil {
		return "", errors.New("bad token json")
	}
	if time.Now().Unix() > p.Exp {
		return "", errors.New("token expired")
	}
	return p.Sub, nil
}

func (m *TokenManager) sign(body string) string {
	mac := hmac.New(sha256.New, m.secret)
	mac.Write([]byte(body))
	return base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
}

// SecureEqual performs a constant-time string comparison.
func SecureEqual(a, b string) bool {
	return subtle.ConstantTimeCompare([]byte(a), []byte(b)) == 1
}

func BearerToken(header string) string {
	header = strings.TrimSpace(header)
	if len(header) > 7 && strings.EqualFold(header[:7], "Bearer ") {
		return strings.TrimSpace(header[7:])
	}
	return ""
}

func RandomToken(prefix string) string {
	// crypto/rand is used through crypto/sha256 seeded token? Keep it explicit in a separate helper.
	return fmt.Sprintf("%s%s", prefix, randomHex(24))
}
