package fita

// The device in a User-Agent, as Fita reads it (contract/devices.json): the same words Analytics shows and a flag rule
// by device compares with. The order matters: an iPad says "Mac OS X", and Android says "Linux".

import (
	"strings"

	"fita.sh/go/internal/secrets"
)

// what is past this is junk or an attack
const maxUserAgent = 512

var (
	botWords = []string{
		"bot", "crawl", "spider", "slurp", "headless", "curl/", "wget/", "python-requests", "go-http-client",
		"httpclient", "java/", "lighthouse", "pingdom", "uptime", "facebookexternalhit",
	}
	phoneWords   = []string{"iPhone", "iPod"}
	desktopWords = []string{"Windows", "CrOS", "Macintosh", "Mac OS X", "Linux", "X11"}
)

// deviceOf is mobile, tablet, desktop, bot or other; "" without a User-Agent.
func deviceOf(userAgent string) string {
	if userAgent == "" {
		return ""
	}
	ua := truncate(userAgent, maxUserAgent)
	mobile := strings.Contains(ua, "Mobile")
	switch {
	case secrets.ContainsAny(strings.ToLower(ua), botWords):
		return "bot"
	case strings.Contains(ua, "iPad"):
		return "tablet"
	case secrets.ContainsAny(ua, phoneWords):
		return "mobile"
	case strings.Contains(ua, "Android"):
		if mobile {
			return "mobile"
		}
		return "tablet"
	case secrets.ContainsAny(ua, desktopWords):
		return "desktop"
	case mobile:
		return "mobile"
	}
	return "other"
}
