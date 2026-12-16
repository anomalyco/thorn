# Source before setting a test's own variables. Tests never inherit the
# caller's Thorn configuration; THORN_BIN only selects the executable.
while IFS= read -r name; do
  [[ $name == THORN_BIN ]] || unset "$name"
done < <(compgen -e | grep '^THORN_' || true)
