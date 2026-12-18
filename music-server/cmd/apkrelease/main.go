// apkrelease 在服务端发布新版本 APK：
//   - 保存版本化 APK 到 <dir>/files/app-<versionCode>.apk
//   - 对保留的最近 N 个旧版本生成差分补丁（MUSICD1 格式）
//   - 原子更新 <dir>/latest.json 清单并清理过期文件
//
// 由 deploy/scripts/publish-apk.sh 调用，也可在服务端手动执行。
package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"music-server/internal/releasediff"
)

type patchEntry struct {
	FromVersionCode int    `json:"from_version_code"`
	FromApkSha256   string `json:"from_apk_sha256"`
	FromSize        int64  `json:"from_size"`
	ToVersionCode   int    `json:"to_version_code"`
	URL             string `json:"url"`
	Size            int64  `json:"size"`
	Sha256          string `json:"sha256"`
}

type manifest struct {
	PackageName             string       `json:"package_name"`
	VersionCode             int          `json:"version_code"`
	VersionName             string       `json:"version_name"`
	MinSupportedVersionCode int          `json:"min_supported_version_code"`
	Mandatory               bool         `json:"mandatory"`
	ApkURL                  string       `json:"apk_url"`
	ApkSha256               string       `json:"apk_sha256"`
	ApkSize                 int64        `json:"apk_size"`
	SignerSha256            string       `json:"signer_sha256"`
	Notes                   string       `json:"notes"`
	PublishedAt             string       `json:"published_at"`
	Patches                 []patchEntry `json:"patches"`
}

var (
	apkFilePattern   = regexp.MustCompile(`^app-(\d+)\.apk$`)
	patchFilePattern = regexp.MustCompile(`^patch-(\d+)-from-(\d+)\.patch$`)
	sha256Pattern    = regexp.MustCompile(`^[0-9a-f]{64}$`)
)

func main() {
	dir := flag.String("dir", "", "release directory (contains latest.json and files/)")
	apkPath := flag.String("apk", "", "path to the new APK")
	packageName := flag.String("package-name", "", "Android package name")
	versionCode := flag.Int("version-code", 0, "new versionCode (must be greater than latest)")
	versionName := flag.String("version-name", "", "new versionName")
	signerSHA := flag.String("signer-sha256", "", "APK signing certificate SHA-256 (lowercase hex)")
	minSupported := flag.Int("min-supported-version-code", 1, "versions below this must install full APK")
	mandatory := flag.Bool("mandatory", false, "mark this update as mandatory")
	notes := flag.String("notes", "", "release notes")
	keep := flag.Int("keep", 3, "number of previous versions to keep for patches")
	flag.Parse()

	if err := run(*dir, *apkPath, *packageName, *versionCode, *versionName, *signerSHA,
		*minSupported, *mandatory, *notes, *keep); err != nil {
		fmt.Fprintln(os.Stderr, "apkrelease:", err)
		os.Exit(1)
	}
}

func run(dir, apkPath, packageName string, versionCode int, versionName, signerSHA string,
	minSupported int, mandatory bool, notes string, keep int) error {
	if dir == "" || apkPath == "" {
		return errors.New("-dir and -apk are required")
	}
	if packageName == "" || versionCode <= 0 || versionName == "" {
		return errors.New("-package-name, -version-code (>0) and -version-name are required")
	}
	notes = strings.TrimSpace(notes)
	if notes == "" {
		return errors.New("-notes is required: every release must include release notes")
	}
	signerSHA = strings.ToLower(strings.TrimSpace(signerSHA))
	if !sha256Pattern.MatchString(signerSHA) {
		return errors.New("-signer-sha256 must be a 64-char lowercase hex sha256")
	}
	if minSupported <= 0 {
		minSupported = 1
	}
	if minSupported > versionCode {
		return errors.New("-min-supported-version-code cannot exceed new versionCode")
	}
	if keep <= 0 {
		keep = 3
	}

	filesDir := filepath.Join(dir, "files")
	if err := os.MkdirAll(filesDir, 0o755); err != nil {
		return fmt.Errorf("create files dir: %w", err)
	}
	if err := os.Chmod(dir, 0o755); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return fmt.Errorf("chmod release dir: %w", err)
	}

	// 读取现有清单并校验版本递增
	manifestPath := filepath.Join(dir, "latest.json")
	var existing *manifest
	if raw, err := os.ReadFile(manifestPath); err == nil {
		var m manifest
		if err := json.Unmarshal(raw, &m); err != nil {
			return fmt.Errorf("parse existing latest.json: %w", err)
		}
		existing = &m
		if m.PackageName != "" && m.PackageName != packageName {
			return fmt.Errorf("package_name mismatch: existing %q, new %q", m.PackageName, packageName)
		}
		if versionCode <= m.VersionCode {
			return fmt.Errorf("version_code %d must be greater than existing %d", versionCode, m.VersionCode)
		}
	} else if !errors.Is(err, fs.ErrNotExist) {
		return fmt.Errorf("read existing latest.json: %w", err)
	}

	newData, err := os.ReadFile(apkPath)
	if err != nil {
		return fmt.Errorf("read new apk: %w", err)
	}
	if len(newData) == 0 {
		return errors.New("new apk is empty")
	}
	newSum := sha256.Sum256(newData)
	newSHA := hex.EncodeToString(newSum[:])

	// 写入版本化 APK（0644，music-server 进程可读）
	apkName := fmt.Sprintf("app-%d.apk", versionCode)
	apkURL := "/api/v1/app/release/files/" + apkName
	if err := writeFileAtomic(filepath.Join(filesDir, apkName), newData, 0o644); err != nil {
		return fmt.Errorf("write apk: %w", err)
	}

	// 收集历史版本 APK（当前新版本除外），按 versionCode 降序
	entries, err := os.ReadDir(filesDir)
	if err != nil {
		return fmt.Errorf("list files dir: %w", err)
	}
	type oldVersion struct {
		code int
		path string
	}
	oldVersions := make([]oldVersion, 0)
	for _, entry := range entries {
		if entry.IsDir() {
			continue
		}
		matches := apkFilePattern.FindStringSubmatch(entry.Name())
		if matches == nil {
			continue
		}
		code, err := strconv.Atoi(matches[1])
		if err != nil || code == versionCode {
			continue
		}
		oldVersions = append(oldVersions, oldVersion{code: code, path: filepath.Join(filesDir, entry.Name())})
	}
	sort.Slice(oldVersions, func(i, j int) bool { return oldVersions[i].code > oldVersions[j].code })
	if len(oldVersions) > keep {
		oldVersions = oldVersions[:keep]
	}

	patches := make([]patchEntry, 0, len(oldVersions))
	keepFiles := map[string]bool{apkName: true}
	for _, old := range oldVersions {
		oldData, err := os.ReadFile(old.path)
		if err != nil {
			return fmt.Errorf("read old apk %d: %w", old.code, err)
		}
		patch, err := releasediff.CreatePatch(oldData, newData)
		if err != nil {
			return fmt.Errorf("create patch from %d to %d: %w", old.code, versionCode, err)
		}
		// 自检：补丁必须能在内存中正确还原新 APK
		restored, err := releasediff.ApplyPatch(oldData, patch)
		if err != nil {
			return fmt.Errorf("self-check patch %d->%d: %w", old.code, versionCode, err)
		}
		restoredSum := sha256.Sum256(restored)
		if hex.EncodeToString(restoredSum[:]) != newSHA {
			return fmt.Errorf("self-check patch %d->%d produced wrong output", old.code, versionCode)
		}
		patchName := fmt.Sprintf("patch-%d-from-%d.patch", versionCode, old.code)
		if err := writeFileAtomic(filepath.Join(filesDir, patchName), patch, 0o644); err != nil {
			return fmt.Errorf("write patch: %w", err)
		}
		patchSum := sha256.Sum256(patch)
		oldSum := sha256.Sum256(oldData)
		patches = append(patches, patchEntry{
			FromVersionCode: old.code,
			FromApkSha256:   hex.EncodeToString(oldSum[:]),
			FromSize:        int64(len(oldData)),
			ToVersionCode:   versionCode,
			URL:             "/api/v1/app/release/files/" + patchName,
			Size:            int64(len(patch)),
			Sha256:          hex.EncodeToString(patchSum[:]),
		})
		keepFiles[patchName] = true
		// 保留旧版本 APK 供下一次发布继续生成补丁
		keepFiles[filepath.Base(old.path)] = true
	}

	m := manifest{
		PackageName:             packageName,
		VersionCode:             versionCode,
		VersionName:             versionName,
		MinSupportedVersionCode: minSupported,
		Mandatory:               mandatory,
		ApkURL:                  apkURL,
		ApkSha256:               newSHA,
		ApkSize:                 int64(len(newData)),
		SignerSha256:            signerSHA,
		Notes:                   notes,
		PublishedAt:             time.Now().UTC().Format(time.RFC3339),
		Patches:                 patches,
	}
	encoded, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return fmt.Errorf("encode manifest: %w", err)
	}
	encoded = append(encoded, '\n')
	if err := writeFileAtomic(manifestPath, encoded, 0o644); err != nil {
		return fmt.Errorf("write manifest: %w", err)
	}

	// 清理不再保留的 APK 与旧补丁（只删除符合命名模式的受管文件）
	for _, entry := range entries {
		name := entry.Name()
		if entry.IsDir() || keepFiles[name] {
			continue
		}
		if apkFilePattern.MatchString(name) || patchFilePattern.MatchString(name) {
			if err := os.Remove(filepath.Join(filesDir, name)); err != nil && !errors.Is(err, fs.ErrNotExist) {
				fmt.Fprintf(os.Stderr, "apkrelease: warn: remove stale %s: %v\n", name, err)
			}
		}
	}

	fmt.Printf("published version %s (%d), apk=%d bytes, patches=%d\n",
		versionName, versionCode, len(newData), len(patches))
	for _, p := range patches {
		fmt.Printf("  patch %d -> %d: %d bytes (%.1f%% of apk)\n",
			p.FromVersionCode, p.ToVersionCode, p.Size, float64(p.Size)*100/float64(len(newData)))
	}
	if existing != nil {
		fmt.Printf("previous version: %s (%d)\n", existing.VersionName, existing.VersionCode)
	}
	fmt.Printf("manifest: %s\n", manifestPath)
	return nil
}

func writeFileAtomic(path string, data []byte, mode os.FileMode) error {
	dir := filepath.Dir(path)
	tmp, err := os.CreateTemp(dir, ".tmp-"+filepath.Base(path)+"-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Chmod(mode); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpName, path); err != nil {
		return err
	}
	cleanup = false
	return nil
}
