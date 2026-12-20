// zap connected to the Fita SDK for Go. zap belongs to the app: the version here is the minimum (Go picks by
// minimal version selection), and the app upgrades whenever it wants. zap's v2 would be another module path,
// and so the upper limit comes for free.
module fita.sh/go/fitazap

go 1.26.0

require (
	fita.sh/go v0.1.0
	go.uber.org/zap v1.27.0
)

require go.uber.org/multierr v1.10.0 // indirect

// In the repository, the main package is the folder above; whoever downloads the module uses the version in
// the require (Go ignores a dependency's replace).
replace fita.sh/go => ../
