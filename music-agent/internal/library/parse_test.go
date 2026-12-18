package library

import "testing"

func TestCleanGenre(t *testing.T) {
	cases := map[string]string{
		"Pop":                     "Pop",
		"Blues":                   "Blues",
		"國語流行樂":                   "國語流行樂",
		"1007823_105337":          "",
		"993817_104099":           "",
		"148":                     "",
		"[60yp.com分享]":            "",
		"wusunk.com收藏":            "",
		"友个人影音":                   "",
		"DSD HIRES高清音乐群299786125": "",
		"www.okgcw.com":           "",
		"QQ:8298675":              "",
		"未知":                      "",
		"未知流派":                    "",
		"unknown":                 "",
		"":                        "",
	}
	for in, want := range cases {
		if got := cleanGenre(in); got != want {
			t.Errorf("cleanGenre(%q)=%q, want %q", in, got, want)
		}
	}
}
