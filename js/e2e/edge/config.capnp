# The Worker of the end-to-end scenario (e2e/edge.sh) on workerd, Cloudflare's runtime: the worker and the built
# @fita-sh/edge as a module of its own (the package imports nothing), the secrets from the environment as Workers
# give them (`env.FITA_KEY`), and the network open to the machine itself, where the test Fita listens.
using Workerd = import "/workerd/workerd.capnp";

const config :Workerd.Config = (
  services = [
    (name = "main", worker = .worker),
    (name = "internet", network = (allow = ["public", "private", "local"])),
  ],
  sockets = [(name = "http", address = "127.0.0.1:0", http = (), service = "main")],
);

const worker :Workerd.Worker = (
  modules = [
    (name = "worker.js", esModule = embed "worker.js"),
    (name = "@fita-sh/edge", esModule = embed "../../packages/edge/dist/index.js"),
  ],
  compatibilityDate = "2026-12-01",
  globalOutbound = "internet",
  bindings = [
    (name = "FITA_KEY", fromEnvironment = "FITA_KEY"),
    (name = "FITA_HOST", fromEnvironment = "FITA_HOST"),
    (name = "FITA_SERVICE", fromEnvironment = "FITA_SERVICE"),
    (name = "FITA_RELEASE", fromEnvironment = "FITA_RELEASE"),
  ],
);
