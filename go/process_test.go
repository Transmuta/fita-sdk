package fita

// The process: the panic that takes the app down, the end of main and SIGTERM, in real processes (the test binary
// itself, called again with FITA_FIXTURE, plays the role of the app).

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http/httptest"
	"os"
	"os/exec"
	"os/signal"
	"runtime"
	"strings"
	"syscall"
	"testing"
	"time"
)

func runFixture(name string) {
	switch name {
	case "panic":
		Init(Options{})
		defer Close(2 * time.Second)
		defer Recover()
		processOrder()
	case "goroutine":
		Init(Options{})
		go func() {
			defer Recover()
			var m map[string]int
			//lint:ignore SA5000 the runtime panic is what this app does
			m["x"] = 1 // a runtime panic, in a goroutine
		}()
		// the panic is what ends the process: a main that finished before it would exit with 0
		time.Sleep(30 * time.Second)
	case "metric-panic":
		Init(Options{})
		defer Close(2 * time.Second)
		defer Recover()
		Metric("orders", 1, nil, Counter)
		processOrder()
	case "panic-options":
		o := Options{Key: testKey}
		Init(o)
		defer Recover()
		panic(fmt.Sprintf("%+v", o))
	case "panic-client":
		Init(Options{})
		defer Recover()
		panic(fmt.Errorf("%+v %#v", std, std.cfg.Load()))
	case "mute-panic":
		Init(Options{})
		defer Close(2 * time.Second)
		defer Recover()
		Info(bg, "x", nil)
		time.Sleep(50 * time.Millisecond)
		panic("x")
	case "mute-flush":
		Init(Options{})
		defer Close(2 * time.Second)
		Info(bg, "x", nil)
		time.Sleep(50 * time.Millisecond)
		Flush(2 * time.Second)
	case "mute-close":
		Init(Options{})
		Info(bg, "x", nil)
		time.Sleep(50 * time.Millisecond)
		Close(2 * time.Second)
		Info(bg, "after", nil)
		if Flag(bg, "x", true) != true || Ready(5*time.Second) || !Flush(2*time.Second) || !Close(2*time.Second) {
			os.Exit(98)
		}
	case "mute-sigterm":
		Init(Options{HandleSIGTERM: true})
		Info(bg, "x", nil)
		time.Sleep(50 * time.Millisecond)
		self, _ := os.FindProcess(os.Getpid())
		_ = self.Signal(syscall.SIGTERM)
		time.Sleep(30 * time.Second)
	case "exit":
		Init(Options{})
		defer Close(2 * time.Second)
		Info(bg, "last log", nil)
	case "sigterm":
		Init(Options{HandleSIGTERM: true})
		Info(bg, "before the signal", nil)
		fmt.Println("ready")
		time.Sleep(30 * time.Second)
	case "sigterm-app":
		Init(Options{})
		defer Close(2 * time.Second)
		ch := make(chan os.Signal, 1)
		signal.Notify(ch, syscall.SIGTERM)
		Info(bg, "before the signal", nil)
		fmt.Println("ready")
		<-ch
		fmt.Println("the app left in its own way")
	default:
		os.Exit(99)
	}
}

func processOrder() {
	panic(fmt.Errorf("unhandled crash: %w", errors.New("negative stock")))
}

func fixture(t *testing.T, name string, f *fakeIngest) *exec.Cmd {
	t.Helper()
	cmd := exec.Command(os.Args[0], "-test.run=^$")
	cmd.Env = append(os.Environ(), "FITA_FIXTURE="+name, "FITA_KEY="+testKey, "FITA_HOST="+f.URL, "FITA_SERVICE=process")
	return cmd
}

func exitCode(err error) int {
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		return exit.ExitCode()
	}
	if err != nil {
		return -1
	}
	return 0
}

func TestAnUnhandledPanicIsSentWrittenToStderrAndExitsWith2LikeGo(t *testing.T) {
	f := newFakeIngest(t)
	cmd := fixture(t, "panic", f)
	var stderr strings.Builder
	cmd.Stderr = &stderr
	started := time.Now()
	code := exitCode(cmd.Run())
	if code != 2 {
		t.Fatalf("exited with %d, and Go exits with 2 on a panic: %s", code, stderr.String())
	}
	if !strings.Contains(stderr.String(), "panic: unhandled crash: negative stock") || !strings.Contains(stderr.String(), "processOrder") {
		t.Fatalf("stderr does not have what Go would write: %s", stderr.String())
	}
	if time.Since(started) > 10*time.Second {
		t.Fatal("it took too long")
	}
	ev := f.waitFor(t, "/api/1/envelope/", 1)[0].event(t)
	values := ev["exception"].(map[string]any)["values"].([]any)
	last := values[len(values)-1].(map[string]any)
	if last["value"] != "unhandled crash: negative stock" || values[0].(map[string]any)["value"] != "negative stock" {
		t.Fatalf("the chain: %v", values)
	}
	mech := last["mechanism"].(map[string]any)
	if mech["type"] != "panic" || mech["handled"] != false {
		t.Fatalf("mechanism: %v", mech)
	}
	frames := last["stacktrace"].(map[string]any)["frames"].([]any)
	if top := frames[len(frames)-1].(map[string]any); top["function"] != "processOrder" {
		t.Fatalf("the top of the stack is where it broke: %v", top)
	}
}

func TestAPanicInAGoroutineIsSentToo(t *testing.T) {
	f := newFakeIngest(t)
	cmd := fixture(t, "goroutine", f)
	var stderr strings.Builder
	cmd.Stderr = &stderr
	if code := exitCode(cmd.Run()); code != 2 {
		t.Fatalf("exited with %d: %s", code, stderr.String())
	}
	if !strings.Contains(stderr.String(), "assignment to entry in nil map") {
		t.Fatalf("stderr: %s", stderr.String())
	}
	last := lastException(t, f)
	if !strings.Contains(fmt.Sprint(last["value"]), "nil map") || last["mechanism"].(map[string]any)["type"] != "panic" {
		t.Fatalf("the error: %v", last)
	}
}

func lastException(t *testing.T, f *fakeIngest) map[string]any {
	ev := f.waitFor(t, "/api/1/envelope/", 1)[0].event(t)
	values := ev["exception"].(map[string]any)["values"].([]any)
	return values[len(values)-1].(map[string]any)
}

func TestTheDeferredCloseSendsWhatIsInTheQueue(t *testing.T) {
	f := newFakeIngest(t)
	if code := exitCode(fixture(t, "exit", f).Run()); code != 0 {
		t.Fatalf("exited with %d", code)
	}
	if got := messages(f.items(t, "/v1/logs")); strings.Join(got, ",") != "last log" {
		t.Fatalf("messages: %v", got)
	}
}

func startUntilReady(t *testing.T, cmd *exec.Cmd) io.ReadCloser {
	t.Helper()
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	line, _ := bufio.NewReader(out).ReadString('\n')
	if strings.TrimSpace(line) != "ready" {
		t.Fatalf("the app did not get ready: %q", line)
	}
	return out
}

func TestWithHandleSIGTERMItSendsWhatIsMissingAndEndsByTheSignal(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("Unix signals")
	}
	f := newFakeIngest(t)
	cmd := fixture(t, "sigterm", f)
	startUntilReady(t, cmd)
	_ = cmd.Process.Signal(syscall.SIGTERM)
	err := cmd.Wait()
	var exit *exec.ExitError
	if !errors.As(err, &exit) {
		t.Fatalf("the process did not end by the signal: %v", err)
	}
	if ws, ok := exit.Sys().(syscall.WaitStatus); !ok || !ws.Signaled() || ws.Signal() != syscall.SIGTERM {
		t.Fatalf("ended with %v, and not by SIGTERM", err)
	}
	if got := messages(f.items(t, "/v1/logs")); strings.Join(got, ",") != "before the signal" {
		t.Fatalf("messages: %v", got)
	}
}

func TestWithTheAppSignalHandlerTheAppDecides(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("Unix signals")
	}
	f := newFakeIngest(t)
	cmd := fixture(t, "sigterm-app", f)
	out := startUntilReady(t, cmd)
	_ = cmd.Process.Signal(syscall.SIGTERM)
	rest, _ := io.ReadAll(out)
	if code := exitCode(cmd.Wait()); code != 0 {
		t.Fatalf("exited with %d", code)
	}
	if !strings.Contains(string(rest), "the app left in its own way") {
		t.Fatalf("stdout: %q", rest)
	}
	if got := messages(f.items(t, "/v1/logs")); strings.Join(got, ",") != "before the signal" {
		t.Fatalf("messages: %v", got)
	}
}

// A Fita that accepts the connection and never answers, for the flag rules too: the app ends within 2 s, whichever
// way it ends.
func TestWithAMuteFitaTheAppEndsInTwoSeconds(t *testing.T) {
	mute, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { mute.Close() })
	f := &fakeIngest{Server: &httptest.Server{URL: "http://" + mute.Addr().String()}}
	for name, want := range map[string]int{"mute-panic": 2, "mute-flush": 0, "mute-close": 0, "mute-sigterm": -1} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			started := time.Now()
			if code := exitCode(fixture(t, name, f).Run()); code != want {
				t.Errorf("exited with %d, want %d", code, want)
			}
			if took := time.Since(started); took > 3500*time.Millisecond {
				t.Errorf("took %s", took)
			}
		})
	}
}
