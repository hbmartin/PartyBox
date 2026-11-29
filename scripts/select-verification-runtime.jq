# simctl can resolve a runtime identifier again at boot, even after creation by path.
# Only choose a model supported by every build CoreSimulator could boot.
def version_parts: (split(".") | map(tonumber)) + [0, 0] | .[:3];

def select_group:
    sort_by(.buildversion) as $group
    | $group[0] as $runtime
    | ($group | map(select(.buildversion == $mapped_build))) as $mapped
    | (if ($mapped | length) > 0 then $mapped else $group end) as $allowed
    | ($allowed | map(.buildversion) | unique) as $builds
    | ($allowed | map([.supportedDeviceTypes[]? | select(.productFamily == $family) | .identifier | strings])) as $models
    | (first($models[0][] | . as $model | select(all($models[]; index($model) != null))) // null) as $device
    | if any($builds[]; . == null or . == "") then
        {error: "\($platform) \($runtime.version) is missing a runtime build number."}
      elif ($builds | length) == 1 and ($allowed[0].bundlePath | length) == 0 then
        {error: "\($platform) \($runtime.version) build \($builds[0]) is missing its runtime bundle path."}
      elif $device != null then
        {family: $family, device: $device, builds: $builds,
         runtime: (if ($builds | length) == 1 then $allowed[0].bundlePath else $runtime.identifier end)}
      elif ($mapped | length) > 0 then
        {error: "\($platform) \($runtime.version) mapped build \($mapped_build) has no \($family) model."}
      elif ($builds | length) > 1 then
        {error: "\($platform) \($runtime.version) builds \($builds | join(", ")) have no common \($family) model."}
      else
        {error: "\($platform) \($runtime.version) build \($builds[0]) has no \($family) model."}
      end;

[.runtimes[] | select(.isAvailable and (.identifier | startswith("com.apple.CoreSimulator.SimRuntime." + $platform + "-"))
    and ((.version | version_parts) >= ($minimum | version_parts)))]
| group_by(.identifier) | sort_by(.[0].version | version_parts) | reverse
| map(select_group)
| first(.[] | select(.device)) // (
    (["No eligible \($family) simulator for \($platform) \($minimum) or later."]
      + (if length == 0 then ["No available runtime meets the deployment target."] else map(.error) end))
    | join("\n") + "\n" | halt_error(1)
  )
