#!/bin/sh
# what agy's sandbox needs (user namespaces, a fresh /proc, Landlock), probed in the triage image: defaults, then loosened
IMG=${TRIAGE_IMAGE:-hackorum-triage}
ENG=${ENGINE:-podman}
probe='
grep -E "^(Seccomp|NoNewPrivs):" /proc/self/status | tr "\n" " "; echo
echo "max_user_namespaces=$(cat /proc/sys/user/max_user_namespaces 2>&1)"
echo "apparmor_restrict=$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>&1)"
echo "lsm=$(cat /sys/kernel/security/lsm 2>&1)"
for a in "-U" "-Ur" "-Urm" "-Urn" "-Urmpf --mount-proc"; do
  if out=$(unshare $a true 2>&1); then echo "unshare $a: ok"; else echo "unshare $a: FAIL $out"; fi
done
python3 -I -c "import ctypes; l=ctypes.CDLL(None, use_errno=True); r=l.syscall(444, None, 0, 1); print(\"landlock abi:\", r, \"errno:\", ctypes.get_errno())"
'
if [ "$1" = "--here" ]; then sh -c "$probe"; exit; fi
if [ "$(basename "$ENG")" = podman ]; then user="--userns=keep-id"; unmask="unmask=ALL"; else user="--user $(id -u):$(id -g)"; unmask="systempaths=unconfined"; fi
for extra in "" "--security-opt $unmask" "--security-opt seccomp=unconfined" "--security-opt seccomp=unconfined --security-opt $unmask"; do
  echo "== $ENG run $extra"
  $ENG run --rm --network none $user --security-opt no-new-privileges --cap-drop ALL --security-opt label=disable $extra --entrypoint /bin/sh "$IMG" -c "$probe"
done
