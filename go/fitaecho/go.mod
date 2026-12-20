// echo (v5) connected to the Fita SDK for Go. echo belongs to the app: the version here is the minimum (Go picks by
// minimal version selection), and the app upgrades whenever it wants. echo's v6 would be another module path,
// and so the upper limit comes for free.
module fita.sh/go/fitaecho

go 1.26.0

require (
	fita.sh/go v0.1.0
	github.com/labstack/echo/v5 v5.4.1
)

require golang.org/x/time v0.15.0 // indirect

// In the repository, the main package is the folder above; whoever downloads the module uses the version in
// the require (Go ignores a dependency's replace).
replace fita.sh/go => ../
