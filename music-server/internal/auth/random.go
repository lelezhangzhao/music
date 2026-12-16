package auth

import (
	"crypto/rand"
	"encoding/hex"
)

func randomHex(n int) string {
	buf := make([]byte, n)
	if _, err := rand.Read(buf); err != nil {
		// crypto/rand failure is unrecoverable for token generation
		panic("crypto/rand failed: " + err.Error())
	}
	return hex.EncodeToString(buf)
}
