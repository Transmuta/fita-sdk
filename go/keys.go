package fita

// The project key and the ingest address (https://fita.sh/docs/sdk, "Configuration").
//
// The key tells the region and the kind: fita_<region>_sec_… (the secret one, only on the server) and
// fita_<region>_pub_… (the public one, in the browser and on phones). The public api's key
// (fita_<region>_api_…) does not send data, and is rejected here so that it does not end up in the wrong place.
//
// The address is the region's (https://in-br.fita.sh) or the Host of the configuration, which can only be
// HTTPS. HTTP only works for the machine itself (localhost, 127.0.0.1, [::1]), in development: the key goes
// in every request, and it cannot cross the network unencrypted.

import (
	"net/url"
	"regexp"
	"strconv"
	"strings"

	"fita.sh/go/internal/secrets"
)

var (
	keyPattern    = regexp.MustCompile(`^fita_([a-z]{2})_(sec|pub)_[A-Za-z0-9_-]{8,200}$`)
	apiKeyPattern = regexp.MustCompile(`^fita_[a-z]{2}_api_`)
	hostnameChars = regexp.MustCompile(`^[a-z0-9.-]+$`)
)

type key struct {
	Value  string `json:"value"`
	Region string `json:"region"`
	Kind   string `json:"kind"` // "secret" ou "public"
}

// sealedKey is the key as the client keeps it: the value only comes out by calling the function. The %+v and the %#v
// of anything that holds it (in a panic, in one of the app's logs) show the function's address, and not the key.
type sealedKey struct {
	Region string
	Kind   string
	reveal func() string
}

func (k key) seal() sealedKey {
	value := k.Value
	return sealedKey{Region: k.Region, Kind: k.Kind, reveal: func() string { return value }}
}

func (k sealedKey) bearer() string { return "Bearer " + k.reveal() }

// parseKey returns the key it read, or the reason it is no good.
func parseKey(raw string) (key, string) {
	value := strings.TrimSpace(raw)
	if value == "" {
		return key{}, "no key"
	}
	if apiKeyPattern.MatchString(value) {
		return key{}, "the public api key does not send data: use the project's ingest key"
	}
	m := keyPattern.FindStringSubmatch(value)
	if m == nil {
		return key{}, "the key is not in Fita's format (fita_br_sec_… or fita_br_pub_…)"
	}
	kind := "public"
	if m[2] == "sec" {
		kind = "secret"
	}
	return key{Value: value, Region: m[1], Kind: kind}, ""
}

// safeHost returns the ingest address, without a trailing slash, or "" if it is not safe.
func safeHost(raw string) string {
	text := strings.TrimSpace(raw)
	if text == "" {
		return ""
	}
	for _, r := range text {
		if r < 0x20 || r == 0x7f || secrets.IsSpace(r) {
			return ""
		}
	}
	u, err := url.Parse(text)
	if err != nil || u.Opaque != "" || u.User != nil || u.RawQuery != "" || u.ForceQuery || u.Fragment != "" || strings.Contains(text, "#") {
		return ""
	}
	scheme := strings.ToLower(u.Scheme)
	host := strings.ToLower(u.Hostname())
	if host == "" {
		return ""
	}
	local := host == "localhost" || host == "127.0.0.1" || host == "::1"
	if !(scheme == "https" || (scheme == "http" && local)) {
		return ""
	}
	var netloc string
	if strings.Contains(host, ":") {
		if host != "::1" {
			return ""
		}
		netloc = "[::1]"
	} else {
		// the standard library has no IDNA table: a domain with accents comes already converted (xn--…)
		if !hostnameChars.MatchString(host) {
			return ""
		}
		netloc = host
	}
	if p := u.Port(); p != "" {
		port, err := strconv.Atoi(p)
		if err != nil || port < 0 || port > 65535 {
			return ""
		}
		if !((scheme == "http" && port == 80) || (scheme == "https" && port == 443)) {
			netloc += ":" + strconv.Itoa(port)
		}
	}
	return strings.TrimRight(scheme+"://"+netloc+u.EscapedPath(), "/")
}

// regionHost is the address of the key's region.
func regionHost(region string) string {
	return "https://in-" + region + ".fita.sh"
}
