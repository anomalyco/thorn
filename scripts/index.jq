# The registry runs resolvers. The client only reads their published data.
def valid: type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._+-]*\\z");
def numeric: test("^[0-9]+([.][0-9]+)*$");
def parts: split(".") | map(tonumber);
if (.versions | type) != "array" then error("expected versions array") end |
(.aliases // {}) as $aliases |
[.versions[] | if type == "string" then {version: .} else . end |
  if (.version | valid) and
     (has("recipe") == false or (.recipe | type == "string" and length > 0 and (test("[[:cntrl:]]") | not)))
  then {version,recipe}
  else error("invalid version entry") end] as $entries |
INDEX($entries[]; .version) as $byVersion |
if ($entries|length) != ($byVersion|length) then error("duplicate release") end |
if ($aliases | type) != "object" or
   any($aliases | to_entries[]; (.key | valid | not) or $byVersion[.key] != null or (.value | valid | not) or $byVersion[.value] == null)
then error("invalid version alias") end |
if $list then
  ($entries | sort_by(.version | if numeric then [1, parts] else [0, .] end) | reverse[].version),
  ($aliases | to_entries[] | "\(.key) -> \(.value)")
elif $byVersion[$selector] then $byVersion[$selector]
elif $aliases[$selector] then $byVersion[$aliases[$selector]]
elif $selector == "latest" or ($selector | test("^[0-9]+([.][0-9]+)?$")) then
  [$entries[] | select(.version | numeric and ($selector == "latest" or startswith($selector + ".")))] |
  max_by(.version | parts) //
  # A two-component release (e.g. postgres 17.6) can be newer than the index.
  if ($selector | contains(".")) and
     any($entries[]; .version | numeric and startswith(($selector | split(".")[0]) + ".") and (split(".") | length == 2))
  then {version:$selector}
  else {version:$selector, unmatched:true} end
else {version:$selector, unlisted:true}
end
