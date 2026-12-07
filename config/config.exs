import Config

config :soot_core,
  ash_domains: [SootCore.Domain]

config :ash_pki,
  ash_domains: [AshPki.Domain]

# Ash >= 3.39 requires an explicit choice of how string length is counted.
# Host applications must set this themselves; a library's config is not
# inherited.
config :ash, default_string_length_count: :codepoints

if File.exists?(Path.join([__DIR__, "#{config_env()}.exs"])) do
  import_config "#{config_env()}.exs"
end
