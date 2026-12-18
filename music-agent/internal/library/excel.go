package library

import (
	"archive/zip"
	"encoding/xml"
	"fmt"
	"io"
	"regexp"
	"strconv"
	"strings"
)

type ExcelMeta struct {
	RawTitle  string
	RawStem   string
	RawArtist string
	Lang      string
	Category  string
}

type xlsxRow struct {
	Cells []xlsxCell `xml:"c"`
}

type xlsxCell struct {
	Ref  string `xml:"r,attr"`
	Type string `xml:"t,attr"`
	V    string `xml:"v"`
	IS   struct {
		T string `xml:"t"`
	} `xml:"is"`
}

var excelExtRe = regexp.MustCompile(`(?i)\.(mp3|flac|wav|ape|aac|m4a|ogg|wma)$`)

// LoadExcelMeta reads the 52ape spreadsheet and maps ID -> title/artist.
func LoadExcelMeta(path string) (map[string]ExcelMeta, error) {
	zr, err := zip.OpenReader(path)
	if err != nil {
		return nil, err
	}
	defer zr.Close()
	var sheet *zip.File
	for _, f := range zr.File {
		if f.Name == "xl/worksheets/sheet1.xml" {
			sheet = f
			break
		}
	}
	if sheet == nil {
		return nil, fmt.Errorf("sheet1.xml not found in %s", path)
	}
	rc, err := sheet.Open()
	if err != nil {
		return nil, err
	}
	defer rc.Close()

	out := make(map[string]ExcelMeta, 61000)
	dec := xml.NewDecoder(rc)
	for {
		tok, err := dec.Token()
		if err == io.EOF {
			break
		}
		if err != nil {
			return nil, err
		}
		se, ok := tok.(xml.StartElement)
		if !ok || se.Name.Local != "row" {
			continue
		}
		var row xlsxRow
		if err := dec.DecodeElement(&row, &se); err != nil {
			return nil, err
		}
		var id, title, artist, lang, category string
		for _, c := range row.Cells {
			idx := colIndex(c.Ref)
			val := strings.TrimSpace(c.V)
			if c.Type == "inlineStr" {
				val = strings.TrimSpace(c.IS.T)
			}
			switch idx {
			case 0:
				id = val
			case 1:
				title = val
			case 2:
				artist = val
			case 4:
				lang = strings.TrimSpace(val)
			case 5:
				category = strings.TrimSpace(val)
			}
		}
		if id == "" {
			continue
		}
		if _, err := strconv.ParseInt(id, 10, 64); err != nil {
			continue
		}
		artist = strings.TrimSpace(artist)
		rawTitle := strings.TrimSpace(title)
		rawStem := cleanTitle(strings.TrimSpace(excelExtRe.ReplaceAllString(rawTitle, "")))
		rawArtist := cleanArtist(artist, true)
		if rawStem == "" && rawArtist == "" {
			continue
		}
		out[id] = ExcelMeta{
			RawTitle: rawTitle, RawStem: rawStem, RawArtist: rawArtist,
			Lang: lang, Category: category,
		}
	}
	return out, nil
}

func colIndex(ref string) int {
	col := 0
	for _, r := range ref {
		if r >= 'A' && r <= 'Z' {
			col = col*26 + int(r-'A'+1)
		} else {
			break
		}
	}
	return col - 1
}

func cleanExcelTitle(title, artist string) string {
	title = strings.TrimSpace(title)
	title = excelExtRe.ReplaceAllString(title, "")
	title = strings.TrimSpace(title)
	if artist != "" {
		for _, sep := range []string{" - ", " -", "- "} {
			suffix := sep + artist
			if strings.HasSuffix(title, suffix) {
				title = strings.TrimSpace(strings.TrimSuffix(title, suffix))
				break
			}
		}
	}
	return title
}
