package releasediff

import (
	"bytes"
	"math/rand"
	"testing"
)

func TestCreateAndApplyPatch(t *testing.T) {
	rng := rand.New(rand.NewSource(42))
	oldData := make([]byte, 200*1024)
	rng.Read(oldData)

	// 构造新版本：插入/删除字节并修改少量片段，模拟新版 APK
	var buf bytes.Buffer
	buf.Write(oldData[:50000])
	buf.Write([]byte("inserted new dex section payload for new release"))
	buf.Write(oldData[50000:120000])
	modified := append([]byte(nil), oldData[120000:140000]...)
	for i := 0; i < len(modified); i += 37 {
		modified[i] ^= 0x5a
	}
	buf.Write(modified)
	buf.Write(oldData[145000:])
	newData := buf.Bytes()

	patch, err := CreatePatch(oldData, newData)
	if err != nil {
		t.Fatalf("CreatePatch: %v", err)
	}
	if len(patch) < HeaderSize || string(patch[:len(Magic)]) != Magic {
		t.Fatalf("bad patch header")
	}
	if len(patch) > len(newData)/2 {
		t.Fatalf("patch too large: %d vs new %d", len(patch), len(newData))
	}
	restored, err := ApplyPatch(oldData, patch)
	if err != nil {
		t.Fatalf("ApplyPatch: %v", err)
	}
	if !bytes.Equal(restored, newData) {
		t.Fatalf("restored data mismatch")
	}
}

func TestPatchCompletelyDifferentData(t *testing.T) {
	rng := rand.New(rand.NewSource(7))
	oldData := make([]byte, 32*1024)
	newData := make([]byte, 40*1024)
	rng.Read(oldData)
	rng.Read(newData)
	patch, err := CreatePatch(oldData, newData)
	if err != nil {
		t.Fatalf("CreatePatch: %v", err)
	}
	restored, err := ApplyPatch(oldData, patch)
	if err != nil {
		t.Fatalf("ApplyPatch: %v", err)
	}
	if !bytes.Equal(restored, newData) {
		t.Fatalf("restored data mismatch")
	}
}

func TestApplyPatchRejectsInvalid(t *testing.T) {
	if _, err := ApplyPatch([]byte("abc"), []byte("bad")); err == nil {
		t.Fatal("expected error for short patch")
	}
	old := []byte("hello world")
	patch, err := CreatePatch(old, []byte("hello brave new world"))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := ApplyPatch([]byte("other"), patch); err == nil {
		t.Fatal("expected old size mismatch")
	}
	if _, err := ApplyPatch(old, patch[:len(patch)-3]); err == nil {
		t.Fatal("expected truncated patch error")
	}
}
