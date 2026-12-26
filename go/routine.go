package fita

// The requests nobody is behind (contract/routine.json and static-assets.json): the orchestrator's health probe, the
// scrape of the metrics endpoint and the static files. Kubernetes calls the probe every few seconds in every pod, and a
// page asks for dozens of files: each would be a trace that spends the plan's quota. Such a request becomes neither a
// trace nor a point of http.server.request.duration.

import (
	"net/http"
	"net/url"
	"path"
	"slices"
	"strings"
)

var defaultIgnoredPaths = []string{"/health", "/healthz", "/ready", "/readyz", "/livez", "/metrics"}

var staticExtensions = []string{
	".ico", ".png", ".jpg", ".jpeg", ".gif", ".svg", ".css", ".js", ".woff", ".woff2", ".ttf", ".eot", ".webp", ".avif",
}

// the files at the root and those of the build of SvelteKit, Next and Nuxt, for an app that serves its page
var staticFiles = []string{
	"/robots.txt", "/sitemap.xml", "/manifest.json", "/browserconfig.xml", "/_app/version.json",
}

var staticFolders = []string{"/_app/immutable/", "/_next/static/", "/_nuxt/"}

// splitList reads a list separated by commas, without the empty pieces.
func splitList(value string) []string {
	var out []string
	for _, piece := range strings.Split(value, ",") {
		if piece = strings.TrimSpace(piece); piece != "" {
			out = append(out, piece)
		}
	}
	return out
}

// readSwitch reads a variable that turns something on or off. ok is false when it says neither, and the code decides.
func readSwitch(variable, value string, warn func(topic, message string)) (on, ok bool) {
	switch strings.ToLower(strings.TrimSpace(value)) {
	case "true", "1", "on", "yes":
		return true, true
	case "false", "0", "off", "no":
		return false, true
	case "":
	default:
		warn("init:"+variable, variable+" takes true or false, and what it has was ignored.")
	}
	return false, false
}

// ignoredPaths is the list in force: the default one and the app's, or none when the app keeps the routine.
func ignoredPaths(own []string, keepRoutine bool) []string {
	if keepRoutine {
		return nil
	}
	out := slices.Clone(defaultIgnoredPaths)
	for _, p := range own {
		if p = strings.TrimSpace(p); p != "" {
			out = append(out, bothSlashes(p))
		}
	}
	return out
}

// bothSlashes puts the leading slash and takes the trailing one.
func bothSlashes(p string) string {
	return "/" + strings.Trim(p, "/")
}

// withoutQuery is the path without the query and the fragment.
func withoutQuery(p string) string {
	if i := strings.IndexAny(p, "?#"); i >= 0 {
		return p[:i]
	}
	return p
}

// isIgnoredPath says whether the path is one of the list, or under one of them. It is compared as the server routes it,
// with . and .. resolved and the escapes decoded: /healthz/../admin is not the probe.
func isIgnoredPath(p string, list []string) bool {
	if len(list) == 0 || p == "" {
		return false
	}
	p = withoutQuery(p)
	if decoded, err := url.PathUnescape(p); err == nil {
		p = decoded
	}
	p = path.Clean("/" + p)
	return slices.ContainsFunc(list, func(ignored string) bool {
		return p == ignored || strings.HasPrefix(p, ignored+"/")
	})
}

// isStaticAsset says whether the request is a GET to a static file.
func isStaticAsset(method, p string) bool {
	if !strings.EqualFold(method, http.MethodGet) {
		return false
	}
	p = withoutQuery(p)
	return slices.Contains(staticFiles, p) || slices.Contains(staticExtensions, path.Ext(p)) ||
		slices.ContainsFunc(staticFolders, func(folder string) bool { return strings.HasPrefix(p, folder) })
}

// skipsRequest says whether the request is left out of the traces and of the request metric.
func (cfg *config) skipsRequest(method, p string) bool {
	return isIgnoredPath(p, cfg.ignorePaths) || (cfg.ignoreStatic && isStaticAsset(method, p))
}
