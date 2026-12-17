package server

import (
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"
)

const (
	loginFailWindow   = 10 * time.Minute
	loginMaxFailures  = 10
	loginLockDuration = 5 * time.Minute
)

// loginLimiter 基于内存的登录失败限流：同一来源在时间窗口内失败达到阈值后
// 短暂锁定，成功登录后清零。单实例部署足够，无需外部依赖。
type loginLimiter struct {
	mu      sync.Mutex
	now     func() time.Time
	entries map[string]*loginAttempt
}

type loginAttempt struct {
	failures    int
	windowStart time.Time
	lockedUntil time.Time
}

func newLoginLimiter() *loginLimiter {
	return &loginLimiter{
		now:     time.Now,
		entries: make(map[string]*loginAttempt),
	}
}

func (l *loginLimiter) allow(key string) (bool, time.Duration) {
	now := l.now()
	l.mu.Lock()
	defer l.mu.Unlock()
	l.pruneLocked(now)
	entry := l.entries[key]
	if entry == nil {
		return true, 0
	}
	if now.Before(entry.lockedUntil) {
		return false, entry.lockedUntil.Sub(now)
	}
	if now.Sub(entry.windowStart) >= loginFailWindow {
		delete(l.entries, key)
	}
	return true, 0
}

func (l *loginLimiter) fail(key string) {
	now := l.now()
	l.mu.Lock()
	defer l.mu.Unlock()
	entry := l.entries[key]
	if entry == nil || now.Sub(entry.windowStart) >= loginFailWindow {
		entry = &loginAttempt{windowStart: now}
		l.entries[key] = entry
	}
	entry.failures++
	if entry.failures >= loginMaxFailures {
		entry.failures = 0
		entry.windowStart = now
		entry.lockedUntil = now.Add(loginLockDuration)
	}
}

func (l *loginLimiter) reset(key string) {
	l.mu.Lock()
	delete(l.entries, key)
	l.mu.Unlock()
}

// pruneLocked 仅在条目过多时清理，避免内存无限增长。
func (l *loginLimiter) pruneLocked(now time.Time) {
	if len(l.entries) < 1024 {
		return
	}
	for key, entry := range l.entries {
		if now.Sub(entry.windowStart) >= loginFailWindow && !now.Before(entry.lockedUntil) {
			delete(l.entries, key)
		}
	}
}

// clientIP 解析客户端来源 IP。部署在 Nginx 反向代理后：Nginx 用
// X-Real-IP 覆盖真实来源；X-Forwarded-For 取最后一个（代理追加的真实地址），
// 防止客户端伪造首段绕过限流。
func clientIP(r *http.Request) string {
	if ip := strings.TrimSpace(r.Header.Get("X-Real-IP")); ip != "" {
		return ip
	}
	if xff := r.Header.Get("X-Forwarded-For"); xff != "" {
		parts := strings.Split(xff, ",")
		if ip := strings.TrimSpace(parts[len(parts)-1]); ip != "" {
			return ip
		}
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

// sameOriginRequest 允许无 Origin 头的非浏览器客户端（Flutter App / Go agent），
// 浏览器来源仅允许与请求 Host 同源，避免跨站 WebSocket 与接口调用。
func sameOriginRequest(r *http.Request) bool {
	origin := strings.TrimSpace(r.Header.Get("Origin"))
	if origin == "" {
		return true
	}
	u, err := url.Parse(origin)
	if err != nil {
		return false
	}
	return strings.EqualFold(u.Host, r.Host)
}
