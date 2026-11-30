# gh rewrites control escapes in API responses

**Symptom:** a marker is stored correctly on GitHub but does not parse when read with `gh`. It holds
`\^[` where it held `\u001b` (factory#141).

**Cause:** `gh` (seen on 2.86.0) rewrites control characters in JSON responses into caret notation, so
that API text can't drive your terminal. It does this on the raw JSON bytes, `--jq` and `--paginate`
included:

- Most of `\u0001`–`\u001f` become `\^A`…`\^_`, which is not a JSON escape. The short forms `\b \t \n \f \r`
  and the escapes for 0009, 000a, 000b and 000d are left alone. 0008 and 000c become `^H` and `^L`:
  a plain value still parses but differs, and a marker, which only spells them, breaks like the rest.
- It matches the characters wherever they stand. A value that only spells `\u001c` becomes `\^\`,
  which leaves a lone backslash and breaks the JSON too.
- Raw C1 characters are rewritten as well. The JSON still parses, but the value differs.

**Fix:** `marker` in `lib/orch-t3.sh` drops colour codes and control characters from every value, then
writes a backslash that stands before a `u` as `\u005c`. Every marker that carries free text goes through it, the foreman's
result marker included.

**Test it against real gh without GitHub:** serve a JSON body from a local HTTP server, then run
`gh api x` with `GH_TOKEN=dummy GH_HOST=github.localhost HTTP_PROXY=http://127.0.0.1:<port> NO_PROXY=`.
The fakes in `test/fakes/` do not rewrite anything, so they can't catch this.
