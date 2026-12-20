// zerolog connected to the Fita SDK for Go. zerolog belongs to the app: the version here is the minimum (Go picks by
// minimal version selection), and the app upgrades whenever it wants. zerolog's v2 would be another module path,
// and so the upper limit comes for free.
module fita.sh/go/fitazerolog

go 1.26.0

require (
	fita.sh/go v0.1.0
	github.com/rs/zerolog v1.33.0
)

require (
	github.com/mattn/go-colorable v0.1.14 // indirect
	github.com/mattn/go-isatty v0.0.20 // indirect
	golang.org/x/sys v0.45.0 // indirect
)

// In the repository, the main package is the folder above; whoever downloads the module uses the version in
// the require (Go ignores a dependency's replace).
replace fita.sh/go => ../
