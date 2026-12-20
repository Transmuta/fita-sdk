import Config

# In the tests, the application starts without turning the SDK on: each test starts its own with FitaSh.init/1.
if config_env() == :test, do: config(:fita_sh, autostart: false)
